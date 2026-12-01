#lang racket/base

;; =============================================================================
;; Layer 4.5 Selection Tracker, Squad Batcher & APM/EPM Governor
;; (`lib/fairplay/selection-batcher.rkt`)
;;
;; Enforces:
;;   1. Mandatory multi-unit squad/box command batching (`unit_tags[]` unioned
;;      into 1 packet per squad/target, or at most 2 spatial wing sub-boxes on
;;      active splash splits; exact 2-tag Templar pairs for Archon morph 1766).
;;   2. Exact Blizzard SC2 replay APM & EPM accounting (1 event when reusing
;;      active-selection-tags; 2 events when switching selection).
;;   3. Hard rolling 60-second APM (`<= 380`), 5-second burst APM (`<= 460`),
;;      and rolling 60-second EPM (`<= 320`) caps.
;;   4. Pre-budget order-diff & 16-loop EPM deduplication (0 APM wasted on spam).
;;   5. 32-loop post-move / post-build worker gather guard (0 mineral decel skips).
;;   6. Legal on-screen control-group binding (never globally sweeping off-screen).
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         racket/set
         "fairplay-types.rkt"
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide selection-batcher?
         make-selection-batcher
         reset-selection-batcher!
         selection-batcher-active-tags
         selection-batcher-control-groups-hash
         selection-batcher-squad-cg-map
         selection-batcher-bind-group!
         selection-batcher-group-contains-all?
         selection-batcher-sync-onscreen-groups!
         selection-batcher-rolling-60s-apm
         selection-batcher-rolling-60s-epm
         selection-batcher-step-budget-events
         selection-batcher-minimap-ready?
         selection-batcher-mark-minimap-used!
         selection-batcher-base-sat-ready?
         selection-batcher-mark-base-sat-used!
         selection-batcher-total-cmds
         selection-batcher-total-apm-events
         selection-batcher-total-epm-events
         selection-batcher-noop-suppressed
         selection-batcher-budget-deferred
         selection-batcher-apm-peak
         selection-batcher-epm-peak
         step-selection-batcher!)

(define ARCHON-MORPH-ABILITY-ID 1766) ; physics: SC2 MORPH_ARCHON requires exact 2 Templar tags
(define ORDER-MATCH-FRAC-THRESHOLD 0.80) ; governor-param: >= 80% squad order match suppresses re-issue
(define MAX-DEDUP-CACHE-ENTRIES 2048) ; governor-param: cap recent signature map size

(struct selection-batcher
  (active-selection-tags
   control-groups              ;; 10-element vector of sorted tag lists (0..9)
   apm-event-log               ;; list of (cons frame cost) within 1344 loops
   epm-event-log               ;; list of frame within 1344 loops
   recent-cmd-sigs             ;; hash: sig -> frame
   minimap-group-last-frame    ;; hasheq: group-sym -> frame
   squad-2box-last-frame       ;; hasheq: group-sym -> frame
   worker-move-build-frame     ;; hasheqv: worker-tag -> frame (32-loop decel-skip blocker)
   base-last-sat-frame         ;; hasheq: base-sym -> frame (48-loop saturation cadence)
   total-emitted-cmds
   total-replay-apm-events
   total-estimated-epm-events
   redundant-noop-suppressed
   budget-deferred-count
   rolling-60s-apm-peak
   rolling-60s-epm-peak)
  #:mutable
  #:transparent)

(define (make-selection-batcher)
  (selection-batcher
   '()
   (make-vector 10 '()) ; physics: SC2 10 control groups 0..9
   '()
   '()
   (make-hash)
   (make-hasheq)
   (make-hasheq)
   (make-hasheqv)
   (make-hasheq)
   0
   0
   0
   0
   0
   0.0
   0.0))

(define (reset-selection-batcher! sb)
  (set-selection-batcher-active-selection-tags! sb '())
  (for ([i (in-range 10)]) ; physics: clear control groups 0..9
    (vector-set! (selection-batcher-control-groups sb) i '()))
  (set-selection-batcher-apm-event-log! sb '())
  (set-selection-batcher-epm-event-log! sb '())
  (hash-clear! (selection-batcher-recent-cmd-sigs sb))
  (hash-clear! (selection-batcher-minimap-group-last-frame sb))
  (hash-clear! (selection-batcher-squad-2box-last-frame sb))
  (hash-clear! (selection-batcher-worker-move-build-frame sb))
  (hash-clear! (selection-batcher-base-last-sat-frame sb))
  (set-selection-batcher-total-emitted-cmds! sb 0)
  (set-selection-batcher-total-replay-apm-events! sb 0)
  (set-selection-batcher-total-estimated-epm-events! sb 0)
  (set-selection-batcher-redundant-noop-suppressed! sb 0)
  (set-selection-batcher-budget-deferred-count! sb 0)
  (set-selection-batcher-rolling-60s-apm-peak! sb 0.0)
  (set-selection-batcher-rolling-60s-epm-peak! sb 0.0)
  (void))

(define (selection-batcher-active-tags sb)
  (selection-batcher-active-selection-tags sb))

(define (selection-batcher-total-cmds sb)
  (selection-batcher-total-emitted-cmds sb))

(define (selection-batcher-total-apm-events sb)
  (selection-batcher-total-replay-apm-events sb))

(define (selection-batcher-total-epm-events sb)
  (selection-batcher-total-estimated-epm-events sb))

(define (selection-batcher-noop-suppressed sb)
  (selection-batcher-redundant-noop-suppressed sb))

(define (selection-batcher-budget-deferred sb)
  (selection-batcher-budget-deferred-count sb))

(define (selection-batcher-apm-peak sb)
  (selection-batcher-rolling-60s-apm-peak sb))

(define (selection-batcher-epm-peak sb)
  (selection-batcher-rolling-60s-epm-peak sb))

(define (canonical-sorted-tags tags)
  (define pos (filter (lambda (t) (and (exact-integer? t) (> t 0))) tags))
  (remove-duplicates (sort pos <) =))

(define (selection-batcher-control-groups-hash sb)
  (define cgs (selection-batcher-control-groups sb))
  (for/hasheqv ([i (in-range 10)] ; physics: control groups 0..9
                #:when (pair? (vector-ref cgs i)))
    (values i (vector-ref cgs i))))

;; Canonical squad -> control-group slot mapping shared with lib/tactics/
(define SQUAD-CG-SLOTS
  '((main-army . 1)
    (squad-main . 1)
    (harass-prong-a . 2)
    (harass-prong-b . 0)
    (home-defense . 3)
    (squad-home . 3)
    (detectors-support . 9)))

(define (selection-batcher-squad-cg-map sb)
  (define cgs (selection-batcher-control-groups sb))
  (for/hasheq ([p (in-list SQUAD-CG-SLOTS)]
               #:when (pair? (vector-ref cgs (cdr p))))
    (values (car p) (cdr p))))

(define (selection-batcher-bind-group! sb idx tags #:append? [append? #t])
  (when (and (exact-integer? idx) (<= 0 idx 9))
    (define cgs (selection-batcher-control-groups sb))
    (define merged
      (if append?
          (canonical-sorted-tags (append (vector-ref cgs idx) tags))
          (canonical-sorted-tags tags)))
    (vector-set! cgs idx merged)))

(define (selection-batcher-group-contains-all? sb idx-list tags)
  (define cgs (selection-batcher-control-groups sb))
  (define bound-set
    (for/fold ([s (seteqv)]) ([idx (in-list idx-list)]
                              #:when (<= 0 idx 9))
      (for/fold ([s2 s]) ([t (in-list (vector-ref cgs idx))])
        (set-add s2 t))))
  (and (pair? tags)
       (for/and ([t (in-list tags)])
         (set-member? bound-set t))))

(define (rec-tag r)
  (cond
    [(fp-entry? r) (fp-entry-tag r)]
    [(hash? r) (hash-ref r 'id (lambda () (hash-ref r 'tag 0)))]
    [else 0]))

(define (rec-xy r)
  (cond
    [(fp-entry? r) (values (fp-entry-x r) (fp-entry-y r) #t)]
    [(hash? r)
     (define rx (hash-ref r 'x #f))
     (define ry (hash-ref r 'y #f))
     (if (and (real? rx) (real? ry))
         (values (exact->inexact rx) (exact->inexact ry) #t)
         (values 0.0 0.0 #f))]
    [else (values 0.0 0.0 #f)]))

(define (rec-sym r)
  (cond
    [(fp-entry? r) (fp-entry-sym r)]
    [(hash? r) (hash-ref r 'type (lambda () (hash-ref r 'unit-type 'unknown)))]
    [else 'unknown]))

(define (rec-unit-hash r)
  (cond
    [(hash? r) r]
    [(and (fp-entry? r) (hash? (fp-entry-unit r))) (fp-entry-unit r)]
    [else #f]))

;; Prunes dead units and binds new ally structures/units ONLY when they lie inside
;; the currently fixated 24x18 camera viewport (never globally sweeping off-screen!).
(define (selection-batcher-sync-onscreen-groups! sb fp cam-x cam-y fixation-ready?)
  (when (frame-perception? fp)
    (define cgs (selection-batcher-control-groups sb))
    ;; 1. Prune dead tags whenever live ally-by-tag map is populated
    (define by-tag (frame-perception-ally-by-tag fp))
    (when (and (hash? by-tag) (> (hash-count by-tag) 0))
      (for ([i (in-range 10)])
        (vector-set! cgs i
                     (filter (lambda (t) (hash-has-key? by-tag t))
                             (vector-ref cgs i))))
      (set-selection-batcher-active-selection-tags!
       sb
       (filter (lambda (t) (hash-has-key? by-tag t))
               (selection-batcher-active-selection-tags sb))))
    ;; 2. Bind structures & units that are currently inside the fixated viewport
    (when fixation-ready?
      (define (bind-entries! entries cg-idx)
        (when (list? entries)
          (define onscreen-tags
            (for/fold ([acc '()]) ([e (in-list entries)])
              (define t (rec-tag e))
              (define-values (ex ey ok?) (rec-xy e))
              (if (and (> t 0) ok? (in-fairplay-viewport? cam-x cam-y ex ey))
                  (cons t acc)
                  acc)))
          (when (pair? onscreen-tags)
            (selection-batcher-bind-group! sb cg-idx onscreen-tags #:append? #t))))
      ;; CG 4: TownHalls
      (bind-entries! (frame-perception-ally-ths fp) 4)
      ;; CG 5..7: Production buildings partitioned by role
      (when (list? (frame-perception-ally-prod-bldgs fp))
        (for ([e (in-list (frame-perception-ally-prod-bldgs fp))])
          (define t (rec-tag e))
          (define-values (ex ey ok?) (rec-xy e))
          (when (and (> t 0) ok? (in-fairplay-viewport? cam-x cam-y ex ey))
            (define sym (rec-sym e))
            (define slot
              (cond
                [(memq sym '(barracks barracks-techlab barracks-tech-lab barracks-reactor gateway warp-gate)) 5] ; governor-param: CG 5 primary infantry/gateway + attached addons
                [(memq sym '(factory factory-techlab factory-tech-lab factory-reactor robotics-facility)) 6] ; governor-param: CG 6 mech/robo + attached addons
                [(memq sym '(starport starport-techlab starport-tech-lab starport-reactor stargate)) 7] ; governor-param: CG 7 air + attached addons
                [else #f]))
            (when slot
              (selection-batcher-bind-group! sb slot (list t) #:append? #t)))))
      ;; CG 8: Tech & upgrade buildings
      (bind-entries! (frame-perception-ally-tech-bldgs fp) 8)
      ;; CG 1: On-screen combat units boxed into main army if unassigned to CG 2/3
      (when (list? (frame-perception-ally-combat-units fp))
        (define cg23
          (list->seteqv (append (vector-ref cgs 2) (vector-ref cgs 3) (vector-ref cgs 0))))
        (define new-main
          (for/fold ([acc '()]) ([e (in-list (frame-perception-ally-combat-units fp))])
            (define t (rec-tag e))
            (define-values (ex ey ok?) (rec-xy e))
            (if (and (> t 0) ok?
                     (not (set-member? cg23 t))
                     (in-fairplay-viewport? cam-x cam-y ex ey))
                (cons t acc)
                acc)))
        (when (pair? new-main)
          (selection-batcher-bind-group! sb 1 new-main #:append? #t)))
      ;; CG 9: On-screen spellcasters & mobile detectors
      (bind-entries! (frame-perception-ally-spellcasters fp) 9)
      (bind-entries! (frame-perception-ally-detectors fp) 9))))

(define (prune-budget-windows! sb frame)
  (define cutoff-60s (- frame FAIRPLAY-LOOPS-PER-MIN))
  (define kept-apm
    (filter (lambda (p) (> (car p) cutoff-60s))
            (selection-batcher-apm-event-log sb)))
  (define kept-epm
    (filter (lambda (f) (> f cutoff-60s))
            (selection-batcher-epm-event-log sb)))
  (set-selection-batcher-apm-event-log! sb kept-apm)
  (set-selection-batcher-epm-event-log! sb kept-epm)
  (values kept-apm kept-epm))

(define (selection-batcher-rolling-60s-apm sb frame)
  (define-values (kept-apm _kept-epm) (prune-budget-windows! sb frame))
  (exact->inexact (for/sum ([p (in-list kept-apm)]) (cdr p))))

(define (selection-batcher-rolling-5s-events sb frame)
  (define cutoff-5s (- frame FAIRPLAY-LOOPS-PER-5S))
  (for/sum ([p (in-list (selection-batcher-apm-event-log sb))]
            #:when (> (car p) cutoff-5s))
    (cdr p)))

(define (selection-batcher-rolling-60s-epm sb frame)
  (define-values (_kept-apm kept-epm) (prune-budget-windows! sb frame))
  (exact->inexact (length kept-epm)))

(define (selection-batcher-step-budget-events sb profile frame)
  (define apm-now (selection-batcher-rolling-60s-apm sb frame))
  (define ev-5s (selection-batcher-rolling-5s-events sb frame))
  (define max-5s
    (inexact->exact
     (floor (* (fairplay-profile-rolling-5s-burst-apm-cap profile)
               (/ (exact->inexact FAIRPLAY-LOOPS-PER-5S)
                  (exact->inexact FAIRPLAY-LOOPS-PER-MIN))))))
  (define rem-60s (max 0 (inexact->exact (floor (- (fairplay-profile-rolling-60s-apm-cap profile) apm-now)))))
  (define rem-5s (max 0 (- max-5s ev-5s)))
  (min rem-60s rem-5s))

(define (selection-batcher-minimap-ready? sb group-id profile frame)
  (define last-f (hash-ref (selection-batcher-minimap-group-last-frame sb) group-id -1000)) ; pro-data: initial ready
  (>= (- frame last-f) (fairplay-profile-minimap-cmd-cd-loops profile)))

(define (selection-batcher-mark-minimap-used! sb group-id frame)
  (hash-set! (selection-batcher-minimap-group-last-frame sb) group-id frame))

(define (selection-batcher-base-sat-ready? sb base-id frame)
  (define last-f (hash-ref (selection-batcher-base-last-sat-frame sb) base-id -1000)) ; pro-data: initial ready
  (>= (- frame last-f) FAIRPLAY-SAT-BASE-CADENCE-LOOPS))

(define (selection-batcher-mark-base-sat-used! sb base-id frame)
  (hash-set! (selection-batcher-base-last-sat-frame sb) base-id frame))

(define (harvest-gather-ability? ab-id)
  (and (memv ab-id '(166 295 298 1183 3666)) #t))

(define (harvest-return-ability? ab-id)
  (and (memv ab-id '(167 296 299 1184 3667)) #t))

(define (move-or-hold-ability? ab-id)
  (and (memv ab-id '(16 18 19 20 3793 3794)) #t))

(define (build-placement-ability? ab-id)
  (or (<= 318 ab-id 333)
      (<= 880 ab-id 895)
      (<= 1152 ab-id 1167)
      (= ab-id 1768)))

;; Checks if live FramePerception unit hashes already show >= 80% of tags
;; executing the exact same order.
(define (batch-already-executing-in-fp? fp tags ab-id target-kind tx ty target-unit-tag)
  (cond
    [(not (frame-perception? fp)) #f]
    [else
     (define by-tag (frame-perception-ally-by-tag fp))
     (cond
       [(or (not (hash? by-tag)) (= (hash-count by-tag) 0) (null? tags)) #f]
       [else
        (define canon-want (sc2-canonical-order-ability ab-id))
        (define matched
          (for/sum ([t (in-list tags)])
            (define e (hash-ref by-tag t #f))
            (define u (rec-unit-hash e))
            (cond
              [(not (hash? u)) 0]
              [else
               (define u-ab (hash-ref u 'order-ability-id 0))
               (define u-canon (sc2-canonical-order-ability u-ab))
               (define same-ab? (or (= u-ab ab-id) (equal? u-canon canon-want)))
               (cond
                 [(not same-ab?) 0]
                 [(eq? target-kind 'unit)
                  (if (= (hash-ref u 'order-target-id 0) target-unit-tag) 1 0)]
                 [(eq? target-kind 'point)
                  (define ox (hash-ref u 'order-target-x #f))
                  (define oy (hash-ref u 'order-target-y #f))
                  (if (and (real? ox) (real? oy)
                           (<= (fairplay-dist2d ox oy tx ty) FAIRPLAY-EPM-POINT-BUCKET-TILES))
                      1
                      0)]
                 [else 1])])))
        (>= (/ (exact->inexact matched) (exact->inexact (length tags)))
            ORDER-MATCH-FRAC-THRESHOLD)])]))

;; Splits point-move/attack intents into 2 wing sub-boxes when allow-2box-split?
;; is #t, cooldown >= 18 loops, and intents span >= 4.5 tiles; otherwise 1 squad box.
(define (collapse-squad-point-group sb grp-sym ab-id queue? intents frame)
  (define prio (apply min (map intent-cmd-priority intents)))
  (define allow-2box?
    (and (ormap intent-cmd-allow-2box-split? intents)
         (>= (length intents) 2)
         (>= (- frame (hash-ref (selection-batcher-squad-2box-last-frame sb) grp-sym -1000))
             FAIRPLAY-2BOX-SPLIT-CD-LOOPS)))
  (define first-i (car intents))
  (define farthest-i
    (argmax (lambda (it)
              (fairplay-dist2d (intent-cmd-target-x first-i)
                               (intent-cmd-target-y first-i)
                               (intent-cmd-target-x it)
                               (intent-cmd-target-y it)))
            intents))
  (define span
    (fairplay-dist2d (intent-cmd-target-x first-i)
                     (intent-cmd-target-y first-i)
                     (intent-cmd-target-x farthest-i)
                     (intent-cmd-target-y farthest-i)))
  (cond
    [(and allow-2box? (>= span FAIRPLAY-2BOX-MIN-SEP-TILES))
     (define ax (intent-cmd-target-x first-i))
     (define ay (intent-cmd-target-y first-i))
     ;; Pick seed A as farthest from first-i, and seed B as farthest from seed A
     (define bx (intent-cmd-target-x farthest-i))
     (define by (intent-cmd-target-y farthest-i))
     (define seed-a
       (argmax (lambda (it)
                 (fairplay-dist2d bx by (intent-cmd-target-x it) (intent-cmd-target-y it)))
               intents))
     (define sax (intent-cmd-target-x seed-a))
     (define say (intent-cmd-target-y seed-a))
     (define-values (wing-a wing-b)
       (partition (lambda (it)
                    (<= (fairplay-dist2d sax say (intent-cmd-target-x it) (intent-cmd-target-y it))
                        (fairplay-dist2d bx by (intent-cmd-target-x it) (intent-cmd-target-y it))))
                  intents))
     (cond
       [(or (null? wing-a) (null? wing-b))
        (collapse-single-point-batch prio grp-sym ab-id queue? intents)]
       [else
        (hash-set! (selection-batcher-squad-2box-last-frame sb) grp-sym frame)
        (append (collapse-single-point-batch prio grp-sym ab-id queue? wing-a)
                (collapse-single-point-batch prio grp-sym ab-id queue? wing-b))])]
    [else
     (collapse-single-point-batch prio grp-sym ab-id queue? intents)]))

(define (collapse-single-point-batch prio grp-sym ab-id queue? intents)
  (define all-tags
    (canonical-sorted-tags (append-map intent-cmd-unit-tags intents)))
  (cond
    [(null? all-tags) '()]
    [else
     (define-values (wx wy wtot)
       (for/fold ([sx 0.0] [sy 0.0] [sw 0.0]) ([it (in-list intents)])
         (define w (max 1.0 (exact->inexact (length (intent-cmd-unit-tags it)))))
         (values (fl+ sx (fl* w (intent-cmd-target-x it)))
                 (fl+ sy (fl* w (intent-cmd-target-y it)))
                 (fl+ sw w))))
     (define cx (fl/ wx (max 1.0 wtot)))
     (define cy (fl/ wy (max 1.0 wtot)))
     (list (cons prio (fairplay-unit-cmd ab-id 'point cx cy 0 all-tags queue?)))]))

;; Coalesces validated intents into candidate `(cons priority fairplay-unit-cmd)` pairs.
;; Enforces:
;;   - One command per unit-tag per step (highest-priority intent wins tag ownership).
;;   - Archon morph (1766) exact 2-tag Templar pair chunking.
;;   - Squad-wide unioning for unit-targeted, no-target, and point move/attack commands.
(define (coalesce-intents-into-batches sb intents frame)
  ;; Sort by priority ascending (P0 first) so each unit tag is claimed once per tick
  (define sorted-intents
    (sort intents < #:key intent-cmd-priority))
  (define claimed-tags (mutable-seteqv))
  (define claimed-rally-tags (mutable-seteqv))
  (define archon-tags '())
  (define archon-prio 2)
  (define archon-queue? #f)
  (define unit-tgt-groups (make-hash))
  (define none-tgt-groups (make-hash))
  (define squad-pt-groups (make-hash))
  (define spell-pt-list '())

  (for ([it (in-list sorted-intents)])
    (define ab-id (intent-cmd-ability-id it))
    ;; Structure rally updates (3690 RALLY_WORKERS / 3673 RALLY_UNITS) are orthogonal to
    ;; structure production/morph/cast queues in SC2 (e.g. CC selected: press S + right-click patch).
    (define active-claim-set
      (if (memv ab-id '(195 196 197 198 3673 3674 3690))
          claimed-rally-tags
          claimed-tags))
    (define fresh-tags
      (for/list ([t (in-list (canonical-sorted-tags (intent-cmd-unit-tags it)))]
                 #:when (not (set-member? active-claim-set t)))
        (set-add! active-claim-set t)
        t))
    (when (pair? fresh-tags)
      (define it*
        (struct-copy intent-cmd it [unit-tags fresh-tags]))
      (cond
        ;; 1. Archon morph (1766): collect distinct Templar tags for exact 2-tag pairing
        [(= ab-id ARCHON-MORPH-ABILITY-ID)
         (set! archon-tags (append archon-tags fresh-tags))
         (set! archon-prio (min archon-prio (intent-cmd-priority it*)))
         (set! archon-queue? (or archon-queue? (intent-cmd-queue? it*)))]
        ;; 2. Unit-targeted commands: merge all units targeting the same target-unit-tag
        [(eq? (intent-cmd-target-kind it*) 'unit)
         (define key (list ab-id (intent-cmd-target-unit-tag it*) (intent-cmd-queue? it*)))
         (hash-set! unit-tgt-groups key (cons it* (hash-ref unit-tgt-groups key '())))]
        ;; 3. No-target commands: merge all producers/units sharing ability-id
        [(eq? (intent-cmd-target-kind it*) 'none)
         (define key (list ab-id (intent-cmd-queue? it*)))
         (hash-set! none-tgt-groups key (cons it* (hash-ref none-tgt-groups key '())))]
        ;; 4. Squad point Move (16) / Attack (23) / Patrol (17) / Gather-Rally (3673):
        ;;    collapse per-unit coordinate fan-outs into 1 squad box (or 2 splash wings)
        [(and (eq? (intent-cmd-target-kind it*) 'point)
              (memv ab-id '(16 17 23 3673 3674 3794 3795)))
         (define key (list (intent-cmd-squad-or-group-id it*) ab-id (intent-cmd-queue? it*)))
         (hash-set! squad-pt-groups key (cons it* (hash-ref squad-pt-groups key '())))]
        ;; 5. Point-targeted builds, Warp-Ins, and precision AoE spells: preserve distinct points,
        ;;    merging only identical 0.5t points
        [else
         (set! spell-pt-list (cons it* spell-pt-list))])))

  (define out '())

  ;; Emit exact 2-tag Archon pairs (dropping any trailing odd singleton Templar tag)
  (let loop ([ts (canonical-sorted-tags archon-tags)])
    (when (>= (length ts) 2)
      (define pair-tags (list (car ts) (cadr ts)))
      (set! out
            (cons (cons archon-prio
                        (fairplay-unit-cmd ARCHON-MORPH-ABILITY-ID 'none 0.0 0.0 0 pair-tags archon-queue?))
                  out))
      (loop (cddr ts))))

  ;; Emit unioned unit-target batches
  (for ([(key grp) (in-hash unit-tgt-groups)])
    (define ab-id (car key))
    (define ttag (cadr key))
    (define q? (caddr key))
    (define prio (apply min (map intent-cmd-priority grp)))
    (define sample (car grp))
    (define tags (canonical-sorted-tags (append-map intent-cmd-unit-tags grp)))
    (when (pair? tags)
      (set! out
            (cons (cons prio
                        (fairplay-unit-cmd ab-id 'unit
                                           (intent-cmd-target-x sample)
                                           (intent-cmd-target-y sample)
                                           ttag tags q?))
                  out))))

  ;; Emit unioned no-target batches
  (for ([(key grp) (in-hash none-tgt-groups)])
    (define ab-id (car key))
    (define q? (cadr key))
    (define prio (apply min (map intent-cmd-priority grp)))
    (define tags (canonical-sorted-tags (append-map intent-cmd-unit-tags grp)))
    (when (pair? tags)
      (set! out
            (cons (cons prio (fairplay-unit-cmd ab-id 'none 0.0 0.0 0 tags q?))
                  out))))

  ;; Emit collapsed squad point batches (1 box or <= 2 splash split wings)
  (for ([(key grp) (in-hash squad-pt-groups)])
    (define grp-sym (car key))
    (define ab-id (cadr key))
    (define q? (caddr key))
    (set! out (append (collapse-squad-point-group sb grp-sym ab-id q? (reverse grp) frame) out)))

  ;; Emit point-targeted builds / Warp-Ins / precision spells
  (for ([it (in-list (reverse spell-pt-list))])
    (set! out
          (cons (cons (intent-cmd-priority it)
                      (fairplay-unit-cmd (intent-cmd-ability-id it)
                                         'point
                                         (intent-cmd-target-x it)
                                         (intent-cmd-target-y it)
                                         0
                                         (intent-cmd-unit-tags it)
                                         (intent-cmd-queue? it)))
                out)))

  out)

(define (cmd-epm-signature cmd)
  (define tags (fairplay-unit-cmd-unit-tags cmd))
  (define tag-sig (if (<= (length tags) 8) tags (take tags 8))) ; pro-data: 8-tag selection prefix
  (define ab-id (fairplay-unit-cmd-ability-id cmd))
  (define tk (fairplay-unit-cmd-target-kind cmd))
  (case tk
    [(point)
     (define bx (inexact->exact (round (/ (fairplay-unit-cmd-target-x cmd) FAIRPLAY-EPM-POINT-BUCKET-TILES))))
     (define by (inexact->exact (round (/ (fairplay-unit-cmd-target-y cmd) FAIRPLAY-EPM-POINT-BUCKET-TILES))))
     (list 'pt tag-sig ab-id bx by)]
    [(unit)
     (list 'u tag-sig ab-id (fairplay-unit-cmd-target-unit-tag cmd))]
    [else
     (list 'n tag-sig ab-id)]))

;; Main selection-batcher step: filters illegal harvest/decel tricks, coalesces into
;; multi-unit batches, deduplicates against live orders & 16-loop EPM window, and
;; admits batches strictly inside rolling 60s APM/EPM and 5s burst budgets.
(define (step-selection-batcher! sb profile fp frame locality-admitted-intents)
  ;; Rewind safety
  (when (and (pair? (selection-batcher-apm-event-log sb))
             (< frame (caar (selection-batcher-apm-event-log sb))))
    (reset-selection-batcher! sb))

  (prune-budget-windows! sb frame)

  ;; Track move/build intents happening in this very step so same-step queued Move->Gather/Build is blocked
  (define move-tags-this-step (mutable-seteqv))
  (for ([it (in-list locality-admitted-intents)]
        #:when (move-or-hold-ability? (intent-cmd-ability-id it)))
    (for ([t (in-list (intent-cmd-unit-tags it))])
      (set-add! move-tags-this-step t)))

  ;; 1. Filter out banned harvest/deceleration/self-push tricks BEFORE coalescing
  (define worker-mb-ht (selection-batcher-worker-move-build-frame sb))
  (define legal-intents
    (for/fold ([acc '()]) ([it (in-list locality-admitted-intents)])
      (define ab-id (intent-cmd-ability-id it))
      (cond
        ;; Never allow explicit HARVEST_RETURN (3667) overrides or loop-0 worker splits
        [(harvest-return-ability? ab-id) acc]
        [(and (= frame 0) (harvest-gather-ability? ab-id)) acc]
        ;; Never allow queued Move -> Build (push-probe-with-building) or Move -> Gather
        [(and (intent-cmd-queue? it)
              (or (harvest-gather-ability? ab-id) (build-placement-ability? ab-id))
              (ormap (lambda (t) (set-member? move-tags-this-step t))
                     (intent-cmd-unit-tags it)))
         acc]
        ;; Enforce 32-loop post-move / post-build gather guard per worker tag (0 decel skips!)
        [(harvest-gather-ability? ab-id)
         (define safe-wtags
           (for/list ([t (in-list (intent-cmd-unit-tags it))]
                      #:when (and (not (set-member? move-tags-this-step t))
                                  (>= (- frame (hash-ref worker-mb-ht t -1000))
                                      FAIRPLAY-DECEL-GUARD-LOOPS)))
             t))
         (if (null? safe-wtags)
             acc
             (cons (struct-copy intent-cmd it [unit-tags safe-wtags]) acc))]
        [else (cons it acc)])))

  ;; 2. Coalesce into squad/box batches (including Archon 1766 exact 2-tag pairs)
  (define batches (coalesce-intents-into-batches sb (reverse legal-intents) frame))

  ;; 3. Pre-budget order-diff & 16-loop EPM deduplication
  (define sig-ht (selection-batcher-recent-cmd-sigs sb))
  (define dedup-loops (fairplay-profile-epm-dedup-loops profile))
  (when (> (hash-count sig-ht) MAX-DEDUP-CACHE-ENTRIES)
    (define old-cut (- frame (* 4 dedup-loops))) ; governor-param: prune stale signatures
    (for ([k (in-list (hash-keys sig-ht))])
      (when (< (hash-ref sig-ht k -1000) old-cut)
        (hash-remove! sig-ht k))))

  (define non-redundant-batches
    (for/fold ([acc '()]) ([prio+cmd (in-list batches)])
      (define cmd (cdr prio+cmd))
      (define sig (cmd-epm-signature cmd))
      (define prev-f (hash-ref sig-ht sig -1000)) ; pro-data: unseen signature sentinel
      ;; Note: repeatable macro train/warp-in/morph commands with distinct cost cycles are not EPM-deduped
      ;; if they are genuine production orders; movement/attack/gather/spell re-issues within 16f ARE deduped!
      (define ab-id (fairplay-unit-cmd-ability-id cmd))
      (define repeatable-prod?
        (or (<= 1413 ab-id 1419) ; physics: Protoss Warp-In multiple units onto power field
            (= ab-id ARCHON-MORPH-ABILITY-ID)))
      (cond
        [(and (not repeatable-prod?)
              (or (<= (- frame prev-f) dedup-loops)
                  (batch-already-executing-in-fp?
                   fp
                   (fairplay-unit-cmd-unit-tags cmd)
                   ab-id
                   (fairplay-unit-cmd-target-kind cmd)
                   (fairplay-unit-cmd-target-x cmd)
                   (fairplay-unit-cmd-target-y cmd)
                   (fairplay-unit-cmd-target-unit-tag cmd))))
         (set-selection-batcher-redundant-noop-suppressed!
          sb (add1 (selection-batcher-redundant-noop-suppressed sb)))
         acc]
        [else (cons prio+cmd acc)])))

  ;; 4. Sort by (priority asc, active-selection-match desc, batch-size desc)
  (define cur-sel (selection-batcher-active-selection-tags sb))
  (define ordered-batches
    (sort non-redundant-batches
          (lambda (a b)
            (define pa (car a))
            (define pb (car b))
            (define ca (cdr a))
            (define cb (cdr b))
            (cond
              [(not (= pa pb)) (< pa pb)]
              [(not (eq? (equal? (fairplay-unit-cmd-unit-tags ca) cur-sel)
                         (equal? (fairplay-unit-cmd-unit-tags cb) cur-sel)))
               (equal? (fairplay-unit-cmd-unit-tags ca) cur-sel)]
              [else (> (length (fairplay-unit-cmd-unit-tags ca))
                       (length (fairplay-unit-cmd-unit-tags cb)))]))))

  ;; 5. Exact SC2 Replay Event Pricing & Budget Admission
  (define apm-cap (fairplay-profile-rolling-60s-apm-cap profile))
  (define epm-cap (fairplay-profile-rolling-60s-epm-cap profile))
  (define max-5s-events
    (inexact->exact
     (floor (* (fairplay-profile-rolling-5s-burst-apm-cap profile)
               (/ (exact->inexact FAIRPLAY-LOOPS-PER-5S)
                  (exact->inexact FAIRPLAY-LOOPS-PER-MIN))))))
  (define apm-60s (selection-batcher-rolling-60s-apm sb frame))
  (define epm-60s (selection-batcher-rolling-60s-epm sb frame))
  (define apm-5s (selection-batcher-rolling-5s-events sb frame))

  (define admitted '())
  (for ([prio+cmd (in-list ordered-batches)])
    (define cmd (cdr prio+cmd))
    (define tags (fairplay-unit-cmd-unit-tags cmd))
    (define same-sel? (equal? tags (selection-batcher-active-selection-tags sb)))
    (define apm-cost (if same-sel? 1 2)) ; physics: 1 SCmdEvent + optional 1 SSelectionDeltaEvent
    (define epm-cost 1)
    (cond
      [(and (<= (+ apm-60s apm-cost) (+ apm-cap 1e-9))
            (<= (+ apm-5s apm-cost) max-5s-events)
            (<= (+ epm-60s epm-cost) (+ epm-cap 1e-9)))
       (set! apm-60s (+ apm-60s apm-cost))
       (set! apm-5s (+ apm-5s apm-cost))
       (set! epm-60s (+ epm-60s epm-cost))
       (set-selection-batcher-active-selection-tags! sb tags)
       (set-selection-batcher-apm-event-log!
        sb (cons (cons frame apm-cost) (selection-batcher-apm-event-log sb)))
       (set-selection-batcher-epm-event-log!
        sb (cons frame (selection-batcher-epm-event-log sb)))
       (hash-set! sig-ht (cmd-epm-signature cmd) frame)
       ;; Record worker move/build timestamp so subsequent gather clicks obey 32-loop guard
       (define ab-id (fairplay-unit-cmd-ability-id cmd))
       (when (or (move-or-hold-ability? ab-id) (build-placement-ability? ab-id))
         (for ([t (in-list tags)])
           (hash-set! worker-mb-ht t frame)))
       (set-selection-batcher-total-emitted-cmds!
        sb (add1 (selection-batcher-total-emitted-cmds sb)))
       (set-selection-batcher-total-replay-apm-events!
        sb (+ (selection-batcher-total-replay-apm-events sb) apm-cost))
       (set-selection-batcher-total-estimated-epm-events!
        sb (+ (selection-batcher-total-estimated-epm-events sb) epm-cost))
       (set! admitted (cons cmd admitted))]
      [else
       (set-selection-batcher-budget-deferred-count!
        sb (add1 (selection-batcher-budget-deferred-count sb)))]))

  (when (> apm-60s (selection-batcher-rolling-60s-apm-peak sb))
    (set-selection-batcher-rolling-60s-apm-peak! sb apm-60s))
  (when (> epm-60s (selection-batcher-rolling-60s-epm-peak sb))
    (set-selection-batcher-rolling-60s-epm-peak! sb epm-60s))

  (reverse admitted))
