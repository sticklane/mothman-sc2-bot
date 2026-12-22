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
         (only-in "../opponent-world-model.rkt" owm-recent-hidden-contacts)
         "../perception/frame-perception.rkt"
         (only-in "../sc2-common.rkt" unit-in-stasis?)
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
           ;; A stationary squad may freeze or thaw with no other state change.
           (eq? (unit-in-stasis? u1) (unit-in-stasis? u2))
           (equal? (hash-ref u1 'cloak #f) (hash-ref u2 'cloak #f))
           (equal? (hash-ref u1 'detected? #f) (hash-ref u2 'detected? #f))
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

(define (queen-unit-rec? u)
  (and (hash? u)
       (or (memq (hash-ref u 'type (hash-ref u 'unit-type #f))
                 '(queen queen-burrowed Queen QueenBurrowed))
           (memv (hash-ref u 'type-id (hash-ref u 'unit-type-id 0)) ; physics: 0 null type-id
                 '(126 127))) ; sc2-constant: UnitTypeId 126 QUEEN, 127 QUEENBURROWED
       #t))

(define (unit-list-identical-skipping-queens? l1 l2)
  (let loop ([a l1] [b l2])
    (cond
      [(eq? a b) #t]
      [(and (pair? a) (queen-unit-rec? (car a))) (loop (cdr a) b)]
      [(and (pair? b) (queen-unit-rec? (car b))) (loop a (cdr b))]
      [(and (pair? a) (pair? b))
       (and (unit-rec-identical? (car a) (car b))
            (loop (cdr a) (cdr b)))]
      [else (and (null? a) (null? b))])))

(define (queen-lists-differ-only-on-unassigned? q1 q2 svs)
  (and (list? svs)
       (let ([in-svs? (lambda (qid)
                        (and (exact-positive-integer? qid)
                             (for/or ([sv (in-list svs)])
                               (memv qid (squad-view-unit-tags sv)))))]
             [q2-by-id (for/hasheqv ([q (in-list q2)] #:when (hash? q))
                         (values (hash-ref q 'id 0) q))] ; physics: 0 null tag
             [q1-ids (for/hasheqv ([q (in-list q1)] #:when (hash? q))
                       (values (hash-ref q 'id 0) #t))]) ; physics: 0 null tag
         (and (for/and ([qu1 (in-list q1)] #:when (hash? qu1))
                (define qid (hash-ref qu1 'id 0)) ; physics: 0 null tag
                (define qu2 (hash-ref q2-by-id qid #f))
                (if qu2
                    (unit-rec-identical? qu1 qu2)
                    (not (in-svs? qid))))
              (for/and ([qu2 (in-list q2)] #:when (hash? qu2))
                (define qid (hash-ref qu2 'id 0)) ; physics: 0 null tag
                (or (hash-has-key? q1-ids qid)
                    (not (in-svs? qid))))))))

(define (fp-registry-inputs-identical? fp1 fp2 [prev-svs #f])
  (or (eq? fp1 fp2)
      (let* ([q1 (frame-perception-ally-queens fp1)]
             [q2 (frame-perception-ally-queens fp2)]
             [queens-same? (unit-list-identical? q1 q2)]
             [unassigned-inject-queen-delta-ok?
              (and (not queens-same?)
                   (list? prev-svs)
                   (= (- (spatial-grid-count (frame-perception-ally-all-grid fp1)) (length q1))
                      (- (spatial-grid-count (frame-perception-ally-all-grid fp2)) (length q2)))
                   (queen-lists-differ-only-on-unassigned? q1 q2 prev-svs))])
        (and (equal? (frame-perception-revealed-tags fp1)
                     (frame-perception-revealed-tags fp2))
             (equal? (frame-perception-prismatic-alignment-tags fp1)
                     (frame-perception-prismatic-alignment-tags fp2))
             (or (= (spatial-grid-count (frame-perception-ally-all-grid fp1))
                    (spatial-grid-count (frame-perception-ally-all-grid fp2)))
                 unassigned-inject-queen-delta-ok?)
             (= (spatial-grid-count (frame-perception-enemy-all-grid fp1))
                (spatial-grid-count (frame-perception-enemy-all-grid fp2)))
             (if unassigned-inject-queen-delta-ok?
                 (unit-list-identical-skipping-queens? (frame-perception-ally-combat-units fp1)
                                                       (frame-perception-ally-combat-units fp2))
                 (unit-list-identical? (frame-perception-ally-combat-units fp1)
                                       (frame-perception-ally-combat-units fp2)))
             (unit-list-identical? (frame-perception-ally-transports fp1)
                                   (frame-perception-ally-transports fp2))
             (unit-list-identical? (frame-perception-ally-detectors fp1)
                                   (frame-perception-ally-detectors fp2))
             (or queens-same? unassigned-inject-queen-delta-ok?)
             ;; Construction, lift and staffing can change a staging route
             ;; even when every fighter and town hall stays in place.
             (eq? (frame-perception-pathing-ref fp1) (frame-perception-pathing-ref fp2))
             (equal? (frame-perception-ally-ths fp1) (frame-perception-ally-ths fp2))
             (unit-list-identical? (frame-perception-ally-in-prog-bldgs fp1)
                                   (frame-perception-ally-in-prog-bldgs fp2))
             (unit-list-identical? (frame-perception-enemy-combat-units fp1)
                                   (frame-perception-enemy-combat-units fp2))
             ;; Weaponless Overseers and Observers can move without any
             ;; change to the combat list or to total unit count.
             (unit-list-identical? (frame-perception-enemy-detectors fp1)
                                   (frame-perception-enemy-detectors fp2))
             (unit-list-identical? (frame-perception-enemy-workers fp1)
                                   (frame-perception-enemy-workers fp2))
             (unit-list-identical? (frame-perception-enemy-ths fp1)
                                   (frame-perception-enemy-ths fp2))))))

(define (extract-cycling-raid-memo-tags raid)
  (cond
    [(not raid) '()]
    [(hash? raid)
     (define ts (hash-ref raid 'unit-tags (hash-ref raid 'tags '())))
     (if (list? ts) ts '())]
    [(list? raid) raid]
    [else
     (define v (struct->vector raid))
     (if (>= (vector-length v) 11) ; governor-param: 13-slot maxout-cycling-directive vector layout
         (list (vector-ref v 7) (vector-ref v 8) (vector-ref v 10)) ; governor-param: active?, raid-tags, target-pt
         v)]))

(define (intent-tactical-memo-compatible? i1 i2)
  (or (equal? i1 i2)
      (and (macro-tactical-intent? i1)
           (macro-tactical-intent? i2)
           (eq? (macro-tactical-intent-posture i1) (macro-tactical-intent-posture i2))
           (eq? (macro-tactical-intent-timing-attack-ready? i1) (macro-tactical-intent-timing-attack-ready? i2))
           (<= (abs (- (exact->inexact (macro-tactical-intent-army-safety-floor i1))
                       (exact->inexact (macro-tactical-intent-army-safety-floor i2))))
               0.5) ; governor-param: <=0.5 supply sub-second OWM passive-drift tolerance
           (equal? (macro-tactical-intent-primary-objective-xy i1) (macro-tactical-intent-primary-objective-xy i2))
           (equal? (macro-tactical-intent-urgent-scout-pad-xy i1) (macro-tactical-intent-urgent-scout-pad-xy i2))
           (equal? (macro-tactical-intent-defend-bases-xy i1) (macro-tactical-intent-defend-bases-xy i2))
           (equal? (macro-tactical-intent-leased-worker-tags i1) (macro-tactical-intent-leased-worker-tags i2))
           (equal? (extract-cycling-raid-memo-tags (macro-tactical-intent-cycling-raid i1))
                   (extract-cycling-raid-memo-tags (macro-tactical-intent-cycling-raid i2)))
           (eq? (macro-tactical-intent-allow-orbital-scan? i1) (macro-tactical-intent-allow-orbital-scan? i2))
           (eq? (macro-tactical-intent-harass-enabled? i1) (macro-tactical-intent-harass-enabled? i2)))))

(define (owm-tactical-context-memo-compatible? c1 c2)
  (or (equal? c1 c2)
      (and (owm-tactical-context? c1)
           (owm-tactical-context? c2)
           (equal? (owm-tactical-context-confirmed-bases c1) (owm-tactical-context-confirmed-bases c2))
           (equal? (owm-tactical-context-confirmed-geysers c1) (owm-tactical-context-confirmed-geysers c2))
           (<= (abs (- (owm-tactical-context-estimated-workers c1) (owm-tactical-context-estimated-workers c2))) 1) ; governor-param: <=1w sub-second OWM passive drift
           (<= (abs (- (owm-tactical-context-unaccounted-bank c1) (owm-tactical-context-unaccounted-bank c2))) 80.0) ; governor-param: <=80M sub-second OWM passive drift
           (eq? (owm-tactical-context-hidden-cloak-risk? c1) (owm-tactical-context-hidden-cloak-risk? c2))
           (<= (abs (- (owm-tactical-context-imminent-supply c1) (owm-tactical-context-imminent-supply c2))) 1.0) ; governor-param: <=1.0sup sub-second OWM passive drift
           (<= (abs (- (owm-tactical-context-believed-army-val c1) (owm-tactical-context-believed-army-val c2))) 80.0) ; governor-param: <=80v sub-second OWM passive drift
           (equal? (owm-tactical-context-siege-count c1) (owm-tactical-context-siege-count c2))
           (eq? (owm-tactical-context-requires-detection? c1) (owm-tactical-context-requires-detection? c2))
           (eq? (owm-tactical-context-requires-anti-air? c1) (owm-tactical-context-requires-anti-air? c2))
           (equal? (owm-tactical-context-enemy-upgrades c1) (owm-tactical-context-enemy-upgrades c2))
           (equal? (owm-tactical-context-urgent-scout-xy c1) (owm-tactical-context-urgent-scout-xy c2)))))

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
                  (and (eq? (tactical-command-batch-kind b) 'batch-hold)
                       (eq? (tactical-command-batch-ability-sym b) 'hold-position)
                       (eq? (tactical-command-batch-selection-mode b) 'control-group)
                       (zero? (tactical-command-batch-target-tag b))
                       (not (tactical-command-batch-target-x b))
                       (not (tactical-command-batch-target-y b)))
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
    [(batch-attack-pos) (if (eq? ab 'scan-move) 19 23)] ; physics: Scan Move or Attack
    [(batch-attack-unit) 23]  ; physics: SC2 23 ATTACK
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
                              #:evacuating-workers [evacuating-workers (seteqv)]
                              #:effects [effects '()]
                              #:chokes [chokes '()]
                              #:natural-wall [natural-wall #f]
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
    (if (and eff-fixated? (not (global-tactical-budget? raw-budget))
             (zero? (fairplay-tactical-budget-max-onscreen-batches raw-budget)))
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
     (define cached-reg-recs
       (let ([raw (hash-ref engine-registry-step-cache-ht st '())])
         (cond [(list? raw) raw]
               [(vector? raw) (list raw)]
               [else '()])))
     (define door (confirmed-natural-door fp natural-wall))
     (define guard
       (and (not door)
            (occupied-wall-guard fp (eq? (macro-tactical-intent-posture intent) 'defend-rush))))
     (define situation-key (cons (or door guard) (owm-recent-hidden-contacts owm frame)))
     (define (worker-raids)
       (hash-ref (hash-ref (squad-registry-tether-map reg) 0 (hasheq))
                 'harass-worker-priority-sids '()))
     (define prior-raids (worker-raids))
     (define (door-guard)
       (hash-ref (squad-registry-visited-sweep-pads reg) 'choke-door-tag #f))
     (define prior-guard (door-guard))
     (define hit-reg-memo
       (findf (lambda (rec)
                (and (vector? rec)
                     (= (vector-length rec) 12) ; governor-param: registry memo includes confirmed door
                     (equal? situation-key (vector-ref rec 11))
                     (<= 1 (- frame (vector-ref rec 0)) 32) ; governor-param: <=32f (1.43s) exact-state registry reuse ceiling
                     (< (vector-ref rec 1) 7) ; governor-param: <=7 exact-state hits per live registry evaluation
                     (intent-tactical-memo-compatible? intent (vector-ref rec 3))
                     (equal? ally-upgrades (vector-ref rec 4))
                     (= (length chokes) (vector-ref rec 5))
                     (owm-tactical-context-memo-compatible? owm-sig (vector-ref rec 6))
                     (goal-directive-tactical-memo-compatible? eff-goal-dir (vector-ref rec 10))
                     (fp-registry-inputs-identical? fp (vector-ref rec 2) (vector-ref rec 7))))
              cached-reg-recs))
     (define-values (squad-views needs-det? home-breach?)
       (if hit-reg-memo
           (begin
             (vector-set! hit-reg-memo 1 (add1 (vector-ref hit-reg-memo 1)))
             (values (vector-ref hit-reg-memo 7)
                     (vector-ref hit-reg-memo 8)
                     (vector-ref hit-reg-memo 9)))
           (step-squad-registry! reg fp owm intent
                                 #:ally-upgrades ally-upgrades
                                 #:chokes chokes
                                 #:confirmed-door door
                                 #:occupied-guard guard
                                 #:goal-directive eff-goal-dir)))
     (define cur-mem-sig
       (for/list ([sv (in-list squad-views)])
         (cons (squad-view-id sv) (squad-view-unit-tags sv))))
     (define prev-cache (hash-ref engine-membership-cache-ht st #f))
     (define mem-unchanged?
       (and (vector? prev-cache)
            (equal? cur-mem-sig (vector-ref prev-cache 0))))
     (unless mem-unchanged?
       (assert-squads-pairwise-disjoint! reg squad-views))
     (unless hit-reg-memo
       ;; Cached views do not restore the live registry. Keep the second
       ;; slot only while both views share membership and tactical roles.
       (cond
         [home-breach? (hash-remove! engine-registry-step-cache-ht st)]
         [else
          (define fresh
            (vector frame 0 fp intent ally-upgrades (length chokes) owm-sig
                    squad-views needs-det? home-breach? eff-goal-dir situation-key))
          (define prior
            (and mem-unchanged?
                 (equal? prior-raids (worker-raids))
                 (equal? prior-guard (door-guard))
                 (findf (lambda (rec)
                          (and (vector? rec)
                               (equal? situation-key (vector-ref rec 11))
                               (<= 0 (- frame (vector-ref rec 0)) 32))) ; governor-param: same reuse window as lookup
                        cached-reg-recs)))
          (hash-set! engine-registry-step-cache-ht st
                     (if prior (list fresh prior) (list fresh)))]))
     (define cam-reqs
       (if (global-tactical-budget? budget)
           '()
           (compute-squad-camera-requests fp squad-views home-breach? effects
                                          #:defense-recall-state ab-st
                                          #:nova-tracker (squad-ability-state-disruptor-tracker ab-st)
                                          #:camera-budget budget
                                          #:nav-meta (hash-ref (squad-registry-tether-map reg) 0 #f))))
     (define batches
       (step-squad-micro! reg ab-st fp squad-views budget oledger
                          #:evacuating-workers evacuating-workers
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
