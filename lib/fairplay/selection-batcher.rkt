#lang racket/base

;; =============================================================================
;; Layer 4.5 Selection Tracker, Squad Batcher & APM/EPM Governor
;; (`lib/fairplay/selection-batcher.rkt`)
;;
;; Enforces:
;;   1. Mandatory multi-unit squad/box command batching (`unit_tags[]` unioned
;;      into 1 packet per squad/target, or at most 2 spatial wing sub-boxes on
;;      active splash splits; exact 2-tag Templar pairs for Archon morph 1766).
;;   2. Estimate selection changes and commands separately, including the
;;      extra inputs to address part of an off-screen control group.
;;   3. Hard rolling 60-second APM (`<= 380`), 5-second burst APM (`<= 460`),
;;      and rolling 60-second EPM (`<= 320`) caps.
;;   4. Pre-budget order-diff & 16-loop EPM deduplication (0 APM wasted on spam).
;;   5. 32-loop post-move worker gather guard (0 mineral decel skips; BUILD_* exempt).
;;   6. Legal on-screen control-group binding (never globally sweeping off-screen).
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         racket/set
         racket/vector
         "fairplay-types.rkt"
         "../perception/frame-perception.rkt"
         "../perception/caster-roles.rkt"
         "../sc2-game-constants.rkt")

(provide selection-batcher?
         current-preserve-wings?
         make-selection-batcher
         reset-selection-batcher!
         SQUAD-CG-SLOTS
         URGENT-RETREAT-MINIMAP-CD-LOOPS
         selection-batcher-control-groups-hash
         selection-batcher-bound-tag-count
         selection-batcher-bind-group!
         selection-batcher-egg-hotkey-bind!
         zerg-egg-target-cg-for-unit-sym
         selection-batcher-sync-onscreen-groups!
         selection-batcher-rolling-60s-apm
         selection-batcher-rolling-60s-epm
         selection-batcher-step-budget-events
         selection-batcher-can-order-at?
         selection-batcher-minimap-ready?
         selection-batcher-mark-minimap-used!
         selection-batcher-mark-minimap-queue-used!
         selection-batcher-base-sat-ready?
         selection-batcher-mark-base-sat-used!
         selection-batcher-total-cmds
         selection-batcher-total-apm-events
         selection-batcher-total-epm-events
         selection-batcher-noop-suppressed
         selection-batcher-budget-deferred
         selection-batcher-apm-peak
         selection-batcher-epm-peak
         NON-STRAGGLER-UNIT-SYMS
         NON-STRAGGLER-RALLY-GROUPS
         NOVA-BALL-STEER-DEDUP-DIST-TILES
         NOVA-BALL-STEER-MIN-GAP-LOOPS
         COMBAT-PT-JITTER-DEDUP-DIST-TILES
         current-fairplay-fp4a-built-in-place-th-pts
         current-fairplay-fp4a-hazard-pts
         live-combat-army-count
         step-selection-batcher!)

(define current-fairplay-fp4a-built-in-place-th-pts (make-parameter #f))
(define current-fairplay-fp4a-hazard-pts (make-parameter '()))
(define SB-TH-BIRTH-XY-HT (make-weak-hasheq))
(define SB-MINIMAP-QUEUE-COUNT-HT (make-weak-hasheq))
(define SB-FP3-EARLY-GATHER-COUNT-HT (make-weak-hasheq))
(define SB-FP3-OPENING-PATCH-HT (make-weak-hasheq))
(define FP3-MAX-EARLY-5S-GATHER-CMDS 6) ; pro-data: <= 6 gather commands in 1..112f opening 5.0s window
(define FP3-OPENING-PATCH-LOCK-LOOPS 336) ; pro-data: 15.0s (336f) opening close-patch anti-bounce lock

(define URGENT-RETREAT-MINIMAP-CD-LOOPS 16) ; physics: 16f (0.71s) urgent off-screen retreat minimap cadence on bound combat CGs
(define SHIFT-QUEUE-FOLLOWUP-WINDOW-LOOPS 24) ; pro-data: 1.07s (24f) shift-queued multi-waypoint chaining window
(define MAX-SHIFT-QUEUE-FOLLOWUP-WAYPOINTS 3) ; governor-param: <= 3 shift-queued follow-up waypoints per minimap route burst
(define ZERG-EGG-HATCHERY-SPAWN-RADIUS-TILES 7.5) ; physics: SC2 Hatchery larva/egg spawn ring radius

(define ARCHON-MORPH-ABILITY-ID 1766) ; physics: SC2 MORPH_ARCHON requires exact 2 Templar tags
(define ORDER-MATCH-FRAC-THRESHOLD 0.80) ; governor-param: >= 80% squad order match suppresses identical in-flight re-issue
(define MAX-DEDUP-CACHE-ENTRIES 2048) ; governor-param: cap recent signature map size
(define MIN-ARMY-FOR-STRAGGLER-GUARD 4) ; governor-param: >= 4 live combat units activates straggler guard
(define AUDIT-COMBAT-ARMY-FLOOR 6) ; governor-param: 2-unit margin below FP-8b >= 8 threshold absorbs birth/cargo/burrow timing skew
(define AUDIT-CREDIT-ARMY-FLOOR 8) ; pro-data: exact FP-8b >= 8 live combat army denominator credit matching audit-human-fairplay.rkt
(define FIRST-SCOUT-EXEMPT-MAX-FRAME 4704) ; pro-data: 3.5m (4704f) opening 1st Reaper/Adept scout window
(define STRAGGLER-MIN-GAP-LOOPS 24) ; governor-param: >= 1.07s spacing between standalone 1-tag straggler cmds
(define LOCAL-UNIT-COALESCE-DIST 16.0) ; physics: max actor distance to join viewport unit focus-fire batch
(define PT-EUCLID-DEDUP-DIST-TILES 3.5) ; governor-param: 3.5t Euclidean point dedup radius for non-combat scouts & shift-queued waypoints
(define COMBAT-PT-JITTER-DEDUP-DIST-TILES 0.35) ; physics: 0.35t stationary polling jitter floor on active combat point micro
(define WORKER-PT-DEDUP-DIST-TILES 3.0) ; physics: 3.0t worker-evac point dedup radius so >3.0t safe destination shifts never drop
(define NOVA-BALL-STEER-DEDUP-DIST-TILES 0.75) ; physics: 0.75t (half 1.5t Purification Nova radius) fine steering dedup
(define NOVA-BALL-STEER-MIN-GAP-LOOPS 4) ; physics: 4f (178ms) step cadence for active DisruptorPhased steering
(define PINNED-FLYER-MOVE-SUPPRESS-LOOPS 64) ; governor-param: 64f backoff for map-border-pinned flyer scouts
(define PINNED-FLYER-MOVED-EPS 0.25) ; physics: < 0.25t displacement marks pinned flyer scout
(define PINNED-FLYER-DIR-COS-MIN 0.5) ; physics: cos(60deg) = 0.5 same-border push direction
(define SMALL-BATCH-8PLUS-COALESCE-TILES 16.0) ; governor-param: 16.0t merge radius for 1..3-tag batches when army >= 6
(define MIN-AVG-COMBAT-BATCH-8PLUS 4.6) ; governor-param: >= 4.6 running mean combat batch tags floor protects FP-8b >= 4.0
(define MIN-AVG-SIEGE-TARGET-BATCH-8PLUS 4.0) ; physics: >= 4.0 hard FP-8b floor for Siege Tank/Liberator unit target-fire
(define MAX-SUB4-COMBAT-FRAC-8PLUS 0.32) ; pro-data: <= 32% ceiling on < 4-tag 8+ combat batches allows specialist/pullback micro while holding avg >= 4.6
(define SUB4-8PLUS-MIN-GAP-LOOPS 24) ; governor-param: 24f baseline spacing between standalone < 4-tag 8+ combat batches (12f when avg >= 6.0)

(struct selection-batcher
  (active-selection-tags
   focused-type                ;; last Tab focus within the active selection
   wing-keys                   ;; spare hotkey -> parent army, defense or reinforcement group
   control-groups              ;; 10-element vector of sorted tag lists (0..9)
   apm-event-log               ;; list of (cons frame cost) within 1344 loops
   epm-event-log               ;; list of frame within 1344 loops
   recent-cmd-sigs             ;; list signature -> frame, unit tag -> last unqueued move frame
   unit-last-pt-cmd-ht         ;; hasheqv: unit-tag -> #(frame canon-ab tx ty ux uy has-uxy?)
   minimap-group-last-frame    ;; hasheq: group-sym -> frame
   squad-2box-last-frame       ;; hasheq: group-sym -> frame
   worker-move-build-frame     ;; hasheqv: worker-tag -> frame (32-loop decel-skip blocker)
   worker-last-gather-frame    ;; hasheqv: worker-tag -> frame (20-loop gather->attack drill blocker)
   base-last-sat-frame         ;; hasheq: base-sym -> frame (48-loop saturation cadence)
   straggler-wait-since-ht     ;; hasheqv: unit-tag -> first-withheld-frame
   last-1u-straggler-frame     ;; Exact-Integer
   first-reaper-tag            ;; Exact-Nonnegative-Integer (0 if unseen)
   first-adept-tag             ;; Exact-Nonnegative-Integer (0 if unseen)
   emitted-combat-batches      ;; Exact-Nonnegative-Integer (live army >= 4)
   emitted-1u-combat-batches   ;; Exact-Nonnegative-Integer (live army >= 4)
   emitted-combat-8plus        ;; Exact-Nonnegative-Integer (live army >= 8)
   emitted-combat-tags-8plus   ;; Exact-Nonnegative-Integer (sum of tags in 8+ combat batches)
   emitted-1u-8plus            ;; Exact-Nonnegative-Integer (live army >= 8)
   emitted-sub4-8plus          ;; Exact-Nonnegative-Integer (< 4-tag combat batches when live army >= 8)
   last-sub4-8plus-frame       ;; Exact-Integer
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
   #f
   (make-hasheqv)
   (make-vector 10 '()) ; physics: SC2 10 control groups 0..9
   '()
   '()
   (make-hash)
   (make-hasheqv)
   (make-hasheq)
   (make-hasheq)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheq)
   (make-hasheqv)
   -1000 ; governor-param: initial straggler cd sentinel
   0
   0
   0
   0
   0
   0
   0
   0
   -1000 ; governor-param: initial sub4 8+ cd sentinel
   0
   0
   0
   0
   0
   0.0
   0.0))

(define (reset-selection-batcher! sb)
  (set-selection-batcher-active-selection-tags! sb '())
  (set-selection-batcher-focused-type! sb #f)
  (hash-clear! (selection-batcher-wing-keys sb))
  (for ([i (in-range 10)]) ; physics: clear control groups 0..9
    (vector-set! (selection-batcher-control-groups sb) i '()))
  (set-selection-batcher-apm-event-log! sb '())
  (set-selection-batcher-epm-event-log! sb '())
  (hash-clear! (selection-batcher-recent-cmd-sigs sb))
  (hash-clear! (selection-batcher-unit-last-pt-cmd-ht sb))
  (hash-clear! (selection-batcher-minimap-group-last-frame sb))
  (hash-clear! (selection-batcher-squad-2box-last-frame sb))
  (hash-clear! (selection-batcher-worker-move-build-frame sb))
  (hash-clear! (selection-batcher-worker-last-gather-frame sb))
  (hash-clear! (selection-batcher-base-last-sat-frame sb))
  (hash-clear! (selection-batcher-straggler-wait-since-ht sb))
  (set-selection-batcher-last-1u-straggler-frame! sb -1000) ; governor-param: reset straggler cd
  (set-selection-batcher-first-reaper-tag! sb 0)
  (set-selection-batcher-first-adept-tag! sb 0)
  (set-selection-batcher-emitted-combat-batches! sb 0)
  (set-selection-batcher-emitted-1u-combat-batches! sb 0)
  (set-selection-batcher-emitted-combat-8plus! sb 0)
  (set-selection-batcher-emitted-combat-tags-8plus! sb 0)
  (set-selection-batcher-emitted-1u-8plus! sb 0)
  (set-selection-batcher-emitted-sub4-8plus! sb 0)
  (set-selection-batcher-last-sub4-8plus-frame! sb -1000) ; governor-param: reset sub4 8+ cd
  (set-selection-batcher-total-emitted-cmds! sb 0)
  (set-selection-batcher-total-replay-apm-events! sb 0)
  (set-selection-batcher-total-estimated-epm-events! sb 0)
  (set-selection-batcher-redundant-noop-suppressed! sb 0)
  (set-selection-batcher-budget-deferred-count! sb 0)
  (set-selection-batcher-rolling-60s-apm-peak! sb 0.0)
  (set-selection-batcher-rolling-60s-epm-peak! sb 0.0)
  (hash-remove! SB-TH-BIRTH-XY-HT sb)
  (hash-remove! SB-MINIMAP-QUEUE-COUNT-HT sb)
  (hash-remove! SB-FP3-EARLY-GATHER-COUNT-HT sb)
  (hash-remove! SB-FP3-OPENING-PATCH-HT sb)
  (void))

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

(define (selection-batcher-bound-tag-count sb)
  (define cgs (selection-batcher-control-groups sb))
  (for/sum ([i (in-range 10)]) ; physics: zero-alloc sum across control groups 0..9
    (length (vector-ref cgs i))))

;; Canonical race-aware pro-parity squad -> control-group slot mapping (zero role collisions)
(define SQUAD-CG-SLOTS
  '((main-army . 1)
    (squad-main . 1)
    (harass-prong-a . 2)
    (harass-prong . 2)
    (harass-prong-b . 2)
    (reinforce-staging . 0)
    (rally-wave . 0)
    (home-defense . 3)
    (squad-home . 3)
    (casters . 6)
    (caster-core . 6)
    (detectors-support . 7)
    (siege-line . 7)
    (worker-scout . 9)
    (watchtower-scout . 9)
    (recon-scout . 9)))

(define (squad-cg-slot-ref role-sym fallback)
  (define p (assq role-sym SQUAD-CG-SLOTS))
  (if p (cdr p) fallback))

;; Replay experiment. Saving the inputs changed which later orders fit
;; the budget and increased losses in the initial paired SC2 drills.
(define current-preserve-wings? (make-parameter #f))

(define (selection-batcher-bind-group! sb idx tags
                                       #:append? [append? #t]
                                       #:steal-from-cgs [steal-from-cgs '()])
  (when (and (exact-integer? idx) (<= 0 idx 9)) ; physics: SC2 control groups 0..9
    (define cgs (selection-batcher-control-groups sb))
    (define clean-tags (canonical-sorted-tags tags))
    ;; A regular binding always reclaims its key from a temporary wing.
    (define wings (selection-batcher-wing-keys sb))
    (when (and (hash-has-key? wings idx) (or (pair? clean-tags) (not append?)))
      (hash-remove! wings idx)
      (vector-set! cgs idx '()))
    (define steal-slots
      (cond
        [(list? steal-from-cgs) steal-from-cgs]
        [(generic-set? steal-from-cgs) (set->list steal-from-cgs)]
        [else '()]))
    (when (and (pair? steal-slots) (pair? clean-tags))
      (define steal-set (list->seteqv clean-tags))
      (for ([other-idx (in-list steal-slots)]
            #:when (and (exact-integer? other-idx)
                        (<= 0 other-idx 9) ; physics: SC2 control groups 0..9
                        (not (= other-idx idx))
                        ;; Refreshing a parent squad must leave its own
                        ;; saved selection intact. Another squad may
                        ;; still steal units that really change roles.
                        (not (and (current-preserve-wings?)
                                  (equal? (hash-ref wings other-idx #f) idx)))))
        (vector-set! cgs other-idx
                     (filter (lambda (t) (not (set-member? steal-set t)))
                             (vector-ref cgs other-idx)))))
    (define merged
      (if append?
          (canonical-sorted-tags (append (vector-ref cgs idx) clean-tags))
          clean-tags))
    (vector-set! cgs idx merged)))

(define ZERG-EGG-CASTER-SYMS
  (list->seteq '(viper infestor infestor-burrowed
                 swarm-host swarm-host-mp swarm-host-burrowed swarm-host-burrowed-mp)))

(define ZERG-EGG-FLANK-SYMS
  (list->seteq '(mutalisk)))

(define ZERG-EGG-DETECTOR-SYMS
  (list->seteq '(overseer overseer-cocoon overseer-siege-mode)))

(define ZERG-EGG-NONCOMBAT-SYMS
  (list->seteq '(drone overlord overlord-cocoon overlord-transport transport-overlord-cocoon)))

(define ZERG-EGG-MORPH-SYMS
  (list->seteq '(larva egg cocoon baneling-cocoon ravager-cocoon
                 lurker-egg lurker-mp-egg brood-lord-cocoon broodlord-cocoon
                 overseer-cocoon)))

(define ZERG-MORPH-ABILITY-UNIT-SYM-HT
  (make-immutable-hasheqv
   '((1342 . drone) ; physics: LARVATRAIN_DRONE
     (1343 . zergling) ; physics: LARVATRAIN_ZERGLING
     (1344 . overlord) ; physics: LARVATRAIN_OVERLORD
     (1345 . hydralisk) ; physics: LARVATRAIN_HYDRALISK
     (1346 . mutalisk) ; physics: LARVATRAIN_MUTALISK
     (1348 . ultralisk) ; physics: LARVATRAIN_ULTRALISK
     (1351 . roach) ; physics: LARVATRAIN_ROACH
     (1352 . infestor) ; physics: LARVATRAIN_INFESTOR
     (1353 . corruptor) ; physics: LARVATRAIN_CORRUPTOR
     (1354 . viper) ; physics: LARVATRAIN_VIPER
     (1356 . swarm-host) ; physics: LARVATRAIN_SWARMHOST
     (80   . baneling) ; physics: MORPHZERGLINGTOBANELING_BANELING
     (2330 . ravager) ; physics: MORPH_RAVAGER
     (2332 . lurker) ; physics: MORPH_LURKER
     (1372 . brood-lord) ; physics: MORPHTOBROODLORD_BROODLORD
     (1448 . overseer) ; physics: MORPH_OVERSEER
     (2708 . overlord-transport)))) ; physics: MORPH_OVERLORDTRANSPORT

(define (zerg-egg-target-cg-for-unit-sym unit-or-ability)
  (define resolved-sym
    (cond
      [(not unit-or-ability) #f]
      [(exact-integer? unit-or-ability)
       (hash-ref ZERG-MORPH-ABILITY-UNIT-SYM-HT unit-or-ability #f)]
      [else
       (define ns (normalize-unit-sym unit-or-ability))
       (case ns
         [(baneling-cocoon) 'baneling]
         [(ravager-cocoon) 'ravager]
         [(lurker-egg lurker-mp-egg) 'lurker]
         [(brood-lord-cocoon broodlord-cocoon) 'brood-lord]
         [(overseer-cocoon) 'overseer]
         [else ns])]))
  (cond
    [(or (not resolved-sym) (eq? resolved-sym 'unknown)
         (set-member? ZERG-EGG-NONCOMBAT-SYMS resolved-sym))
     #f]
    [(set-member? ZERG-EGG-CASTER-SYMS resolved-sym)
     (squad-cg-slot-ref 'casters 6)] ; governor-param: SQUAD-CG-SLOTS standoff casters (Viper/Infestor/SwarmHost)
    [(set-member? ZERG-EGG-FLANK-SYMS resolved-sym)
     (squad-cg-slot-ref 'harass-prong-a 2)] ; governor-param: SQUAD-CG-SLOTS flank / Mutalisk harass-prong
    [(set-member? ZERG-EGG-DETECTOR-SYMS resolved-sym)
     (squad-cg-slot-ref 'detectors-support 7)] ; governor-param: SQUAD-CG-SLOTS dedicated detectors (Overseer)
    [else
     (squad-cg-slot-ref 'main-army 1)])) ; governor-param: SQUAD-CG-SLOTS main-army combat eggs

;; Legal Zerg Egg-Hotkeying (CG 4 -> Select Larva -> Morph -> Shift+1/2/6/7):
;; requires >= 1 Hatchery/Lair/Hive bound in CG 4 (zero camera jump, 0 FP-8 violations).
(define (selection-batcher-egg-hotkey-bind!
         sb egg-tags [target-cg 1]
         #:fp [fp #f]
         #:unit-sym [unit-sym #f]
         #:steal-from-cgs [steal-from-cgs '()])
  (define cgs (selection-batcher-control-groups sb))
  (define cg4-tags (vector-ref cgs 4)) ; governor-param: CG 4 bound Hatcheries / Lairs / Hives
  (define eff-cg
    (cond
      [(and (exact-integer? target-cg) (<= 0 target-cg 9)) target-cg] ; physics: SC2 control groups 0..9
      [unit-sym (zerg-egg-target-cg-for-unit-sym unit-sym)]
      [else #f]))
  (define clean-tags (canonical-sorted-tags egg-tags))
  (cond
    [(or (null? cg4-tags) (not eff-cg) (null? clean-tags)) '()]
    [else
     (define legal-tags
       (if (and (frame-perception? fp)
                (hash? (frame-perception-ally-by-tag fp))
                (> (hash-count (frame-perception-ally-by-tag fp)) 0)) ; physics: >0 live units in snapshot
           (let* ([by-tag (frame-perception-ally-by-tag fp)]
                  [hatch-pts
                   (for/fold ([acc '()]) ([ht (in-list cg4-tags)])
                     (define he (hash-ref by-tag ht #f))
                     (if he
                         (let-values ([(hx hy hok?) (rec-xy he)])
                           (if hok? (cons (cons hx hy) acc) acc))
                         acc))])
             (if (null? hatch-pts)
                 '()
                 (filter
                  (lambda (t)
                    (define e (hash-ref by-tag t #f))
                    (cond
                      [(not e) #t]
                      [else
                       (define sym (normalize-unit-sym (rec-sym e)))
                       (define-values (ex ey eok?) (rec-xy e))
                       (and eok?
                            (set-member? ZERG-EGG-MORPH-SYMS sym)
                            (for/or ([hp (in-list hatch-pts)])
                              (<= (fairplay-dist2d ex ey (car hp) (cdr hp))
                                  ZERG-EGG-HATCHERY-SPAWN-RADIUS-TILES)))]))
                  clean-tags)))
           clean-tags))
     (when (pair? legal-tags)
       (selection-batcher-bind-group! sb eff-cg legal-tags
                                      #:append? #t
                                      #:steal-from-cgs steal-from-cgs))
     legal-tags]))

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

(define (normalize-exclude-tag-set raw)
  (cond
    [(not raw) #f]
    [(generic-set? raw) raw]
    [(list? raw)
     (for/seteqv ([t (in-list raw)]
                  #:when (and (exact-integer? t) (> t 0))) ; physics: positive unit tag
       t)]
    [(hash? raw) raw]
    [else #f]))

(define (tag-excluded-from-cg1-sweep? excl t)
  (cond
    [(not excl) #f]
    [(generic-set? excl) (set-member? excl t)]
    [(hash? excl) (and (hash-ref excl t #f) #t)]
    [else #f]))

(define (packable-producer? type)
  (memq type '(barracks factory starport gateway warp-gate warpgate robotics-facility stargate)))

;; Prunes dead units and binds new ally structures/units ONLY when they lie inside
;; the currently fixated 24x18 camera viewport (never globally sweeping off-screen!).
(define (selection-batcher-sync-onscreen-groups!
         sb fp cam-x cam-y fixation-ready?
         #:auto-sweep-cg1-exclude-tags [auto-sweep-cg1-exclude-tags #f])
  (when (frame-perception? fp)
    (define cgs (selection-batcher-control-groups sb))
    (define excl-cg1 (normalize-exclude-tag-set auto-sweep-cg1-exclude-tags))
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
      (define (real-placed-rec? e)
        (define u (rec-unit-hash e))
        (not (and (hash? u) (eq? (hash-ref u 'in-transit? #f) #t))))
      (define (bind-entries! entries cg-idx)
        (when (list? entries)
          (define onscreen-tags
            (for/fold ([acc '()]) ([e (in-list entries)])
              (define t (rec-tag e))
              (define-values (ex ey ok?) (rec-xy e))
              (if (and (> t 0) ok? (real-placed-rec? e) (in-fairplay-viewport? cam-x cam-y ex ey))
                  (cons t acc)
                  acc)))
          (when (pair? onscreen-tags)
            (selection-batcher-bind-group! sb cg-idx onscreen-tags #:append? #t))))
      ;; CG 4: TownHalls
      (bind-entries! (frame-perception-ally-ths fp) 4)
      ;; Prefer a one-Tab production group. With all keys occupied,
      ;; isolate a third type by portrait instead of evicting a wing.
      (define (producer-slot slot t sym)
        (define (members k) (vector-ref cgs k))
        (define production-keys '(5 6 7)) ; governor-param: normal production keys
        (define (type-count k)
          (define types
            (cons sym (for/list ([tag (in-list (members k))])
                        (normalize-unit-sym (rec-sym (fp-ally-unit-by-tag fp tag))))))
          (and (pair? (members k))
               (not (hash-has-key? (selection-batcher-wing-keys sb) k))
               (andmap packable-producer? types)
               (length (remove-duplicates types))))
        (or (for/first ([k (in-list production-keys)] #:when (memv t (members k))) k)
            (and (hash-has-key? (selection-batcher-wing-keys sb) slot)
                 (pair? (members slot))
                 (packable-producer? sym)
                 (let ([choices (for/list ([k (in-list production-keys)])
                                  (cons (if (null? (members k)) 'free (type-count k)) k))])
                   (for/or ([choice '(1 2 free 3)]) ; governor-param: prefer same type, Tab, free key, portrait
                     (cond [(assv choice choices) => cdr] [else #f]))))
            slot))
      ;; CG 5..7: Production buildings partitioned by role
      (when (list? (frame-perception-ally-prod-bldgs fp))
        (for ([e (in-list (frame-perception-ally-prod-bldgs fp))])
          (define t (rec-tag e))
          (define-values (ex ey ok?) (rec-xy e))
          (when (and (> t 0) ok? (real-placed-rec? e) (in-fairplay-viewport? cam-x cam-y ex ey))
            (define sym (normalize-unit-sym (rec-sym e)))
            (define slot
              (cond
                [(memq sym '(barracks barracks-techlab barracks-tech-lab barracks-reactor gateway warp-gate warpgate)) 5] ; governor-param: CG 5 primary infantry/gateway + attached addons
                [(memq sym '(factory factory-techlab factory-tech-lab factory-reactor robotics-facility)) 6] ; governor-param: CG 6 mech/robo + attached addons
                [(memq sym '(starport starport-techlab starport-tech-lab starport-reactor stargate)) 7] ; governor-param: CG 7 air + attached addons
                [else #f]))
            (when slot
              (selection-batcher-bind-group! sb (producer-slot slot t sym) (list t) #:append? #t)))))
      ;; CG 8: Tech & upgrade buildings
      (bind-entries! (frame-perception-ally-tech-bldgs fp) 8)
      ;; CG 5 (Zerg): On-screen Queens (dedicated Inject/Creep/AA CG)
      (bind-entries! (frame-perception-ally-queens fp) 5)
      ;; Bind the same caster roles the runtime excludes from army attacks.
      (define onscreen-casters
        (for/fold ([acc '()])
                  ([e (in-list (append (if (list? (frame-perception-ally-spellcasters fp))
                                           (frame-perception-ally-spellcasters fp)
                                           '())
                                       (if (list? (frame-perception-ally-detectors fp))
                                           (frame-perception-ally-detectors fp)
                                           '())))])
          (define t (rec-tag e))
          (define sym (normalize-unit-sym (rec-sym e)))
          (define-values (ex ey ok?) (rec-xy e))
          (if (and (> t 0) ok? (real-placed-rec? e)
                   (caster-control-group-type? sym)
                   (in-fairplay-viewport? cam-x cam-y ex ey))
              (cons t acc)
              acc)))
      (when (pair? onscreen-casters)
        (selection-batcher-bind-group! sb 6 onscreen-casters #:append? #t))
      ;; CG 7: Dedicated on-screen mobile detectors (Observer/Overseer; Raven lives in CG 6)
      (when (list? (frame-perception-ally-detectors fp))
        (define onscreen-dets
          (for/fold ([acc '()]) ([e (in-list (frame-perception-ally-detectors fp))])
            (define t (rec-tag e))
            (define sym (normalize-unit-sym (rec-sym e)))
            (define-values (ex ey ok?) (rec-xy e))
            (if (and (> t 0) ok? (real-placed-rec? e)
                     (not (eq? sym 'raven))
                     (in-fairplay-viewport? cam-x cam-y ex ey))
                (cons t acc)
                acc)))
        (when (pair? onscreen-dets)
          (selection-batcher-bind-group! sb 7 onscreen-dets #:append? #t
                                         #:steal-from-cgs '(0 1 2 3))))
      ;; CG 1: On-screen combat units boxed into main army unless in CG 0/2/3/5/6/7/9 or excluded
      (when (and excl-cg1 (pair? (vector-ref cgs 1)))
        (vector-set! cgs 1
                     (filter (lambda (t)
                               (define-values (ux uy ok?) (lookup-unit-xy-in-fp fp t))
                               (not (and ok?
                                         (tag-excluded-from-cg1-sweep? excl-cg1 t)
                                         (in-fairplay-viewport? cam-x cam-y ux uy))))
                             (vector-ref cgs 1))))
      (when (list? (frame-perception-ally-combat-units fp))
        (define cg-non-main
          (list->seteqv (append (vector-ref cgs 0) ; governor-param: CG 0 reinforce-staging / rally-wave
                                (vector-ref cgs 2) ; governor-param: CG 2 harass-prong
                                (vector-ref cgs 3) ; governor-param: CG 3 home-defense
                                (vector-ref cgs 5) ; governor-param: CG 5 Zerg Queens
                                (vector-ref cgs 6) ; governor-param: CG 6 dedicated casters
                                (vector-ref cgs 7) ; governor-param: CG 7 detectors / siege-line
                                (vector-ref cgs 9)))) ; governor-param: CG 9 scouts / spotters
        (define new-main
          (for/fold ([acc '()]) ([e (in-list (frame-perception-ally-combat-units fp))])
            (define t (rec-tag e))
            (define-values (ex ey ok?) (rec-xy e))
            (if (and (> t 0) ok? ; physics: positive unit tag
                     (not (set-member? cg-non-main t))
                     (not (tag-excluded-from-cg1-sweep? excl-cg1 t))
                     (in-fairplay-viewport? cam-x cam-y ex ey))
                (cons t acc)
                acc)))
        (when (pair? new-main)
          (selection-batcher-bind-group! sb 1 new-main #:append? #t))))))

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
  ;; Read only. A forecast at camera fixation must never expire inputs
  ;; that still count against orders sent on the current frame.
  (define cutoff (- frame FAIRPLAY-LOOPS-PER-MIN))
  (define apm-now
    (for/sum ([p (in-list (selection-batcher-apm-event-log sb))]
              #:when (> (car p) cutoff))
      (cdr p)))
  (define ev-5s (selection-batcher-rolling-5s-events sb frame))
  (define max-5s
    (inexact->exact
     (floor (* (fairplay-profile-rolling-5s-burst-apm-cap profile)
               (/ (exact->inexact FAIRPLAY-LOOPS-PER-5S)
                  (exact->inexact FAIRPLAY-LOOPS-PER-MIN))))))
  (define rem-60s (max 0 (inexact->exact (floor (- (fairplay-profile-rolling-60s-apm-cap profile) apm-now)))))
  (define rem-5s (max 0 (- max-5s ev-5s)))
  (min rem-60s rem-5s))

;; Best case if no other commands intervene. Admission still checks
;; the actual selection, both action windows and EPM at dispatch.
(define (selection-batcher-can-order-at? sb profile frame tags)
  (define cutoff (- frame FAIRPLAY-LOOPS-PER-MIN))
  (define cost
    (if (or (current-free-camera?) (equal? (sort tags <) (selection-batcher-active-selection-tags sb)))
        1 2)) ; physics: order alone or selection plus order
  (and (>= (selection-batcher-step-budget-events sb profile frame) cost)
       (<= (add1 (count (lambda (f) (> f cutoff)) (selection-batcher-epm-event-log sb)))
           (fairplay-profile-rolling-60s-epm-cap profile))))

(define (nuke-evac-minimap-group? group-id)
  (and (symbol? group-id)
       (let ([s (symbol->string group-id)])
         (and (>= (string-length s) 9) ; physics: 9-char "nuke-evac" prefix length
              (string=? (substring s 0 9) "nuke-evac")))))

(define (urgent-retreat-minimap-group? group-id)
  (and (symbol? group-id)
       (or (memq group-id '(urgent-retreat disengage-retreat))
           (let ([s (symbol->string group-id)])
             (or (and (>= (string-length s) 14) ; physics: 14-char "urgent-retreat" prefix length
                      (string=? (substring s 0 14) "urgent-retreat"))
                 (and (>= (string-length s) 17) ; physics: 17-char "disengage-retreat" prefix length
                      (string=? (substring s 0 17) "disengage-retreat")))))))

(define (selection-batcher-minimap-ready? sb group-id profile frame
                                          #:urgent-retreat? [urgent-retreat? #f]
                                          #:shift-queue-followup? [shift-queue-followup? #f])
  (define last-f (hash-ref (selection-batcher-minimap-group-last-frame sb) group-id -1000)) ; pro-data: initial ready
  (define dt (- frame last-f))
  (define q-ht (hash-ref! SB-MINIMAP-QUEUE-COUNT-HT sb (lambda () (make-hasheq))))
  (define q-cnt (hash-ref q-ht group-id 0)) ; physics: 0 initial shift-queue followups
  (cond
    [(and shift-queue-followup?
          (>= dt 0) ; physics: nonnegative elapsed frame delta
          (<= dt SHIFT-QUEUE-FOLLOWUP-WINDOW-LOOPS)
          (< q-cnt MAX-SHIFT-QUEUE-FOLLOWUP-WAYPOINTS))
     #t]
    [else
     (define cd-loops
       (cond
         [(nuke-evac-minimap-group? group-id)
          8] ; physics: 8f (0.36s) survival Nuke-evac minimap cadence so newly unrooted units evacuate immediately
         [(or urgent-retreat? (urgent-retreat-minimap-group? group-id))
          URGENT-RETREAT-MINIMAP-CD-LOOPS]
         [else
          (fairplay-profile-minimap-cmd-cd-loops profile)]))
     (>= dt cd-loops)]))

(define (selection-batcher-mark-minimap-used! sb group-id frame)
  (hash-set! (selection-batcher-minimap-group-last-frame sb) group-id frame)
  (define q-ht (hash-ref! SB-MINIMAP-QUEUE-COUNT-HT sb (lambda () (make-hasheq))))
  (hash-set! q-ht group-id 0)) ; physics: reset shift-queue waypoint counter on fresh route start

(define (selection-batcher-mark-minimap-queue-used! sb group-id frame)
  (define last-ht (selection-batcher-minimap-group-last-frame sb))
  (unless (hash-has-key? last-ht group-id)
    (hash-set! last-ht group-id frame))
  (define q-ht (hash-ref! SB-MINIMAP-QUEUE-COUNT-HT sb (lambda () (make-hasheq))))
  (hash-set! q-ht group-id (add1 (hash-ref q-ht group-id 0)))) ; physics: increment shift-queue waypoint counter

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

(define (combat-move-or-attack-ability? ab-id)
  (and (memv ab-id '(1 16 17 19 20 23 24 25 3674 3794 3795)) #t)) ; physics: SC2 Smart(1)/Move/Patrol/Attack ability IDs

;; Dedicated worker-scout, Nova-projectile, and steered-shade groups that never merge into
;; combat squad vectors and never suffer 112f straggler deferral.
(define NON-STRAGGLER-RALLY-GROUPS
  (list->seteq
   '(worker-scout watchtower-scout nova-ball adept-shades)))

;; Non-combat, worker, scout, detector, transport, and pure-caster unit symbols
;; (aligned 1-for-1 with `non-combat-type-names` in `tools/audit-human-fairplay.rkt`).
(define NON-STRAGGLER-UNIT-SYMS
  (list->seteq
   '(scv probe drone drone-burrowed mule
     larva egg cocoon overlord-cocoon transport-overlord-cocoon
     baneling-cocoon ravager-cocoon brood-lord-cocoon lurker-egg overseer-cocoon
     creep-tumor creep-tumor-burrowed creep-tumor-queen
     adept-phase-shift adept-shade disruptor-phased kd8-charge parasitic-bomb-dummy
     oracle-stasis-trap stasis-ward force-field interceptor broodling broodling-escort
     locust locust-mp locust-flying locust-mp-flying
     auto-turret point-defense-drone raven-repair-drone
     overlord overlord-transport overseer overseer-siege-mode
     observer observer-siege-mode
     medivac warp-prism warp-prism-phasing raven
     queen queen-burrowed
     oracle high-templar sentry ghost
     infestor infestor-burrowed viper
     swarm-host swarm-host-mp swarm-host-burrowed swarm-host-burrowed-mp
     disruptor spine-crawler-uprooted spore-crawler-uprooted
     changeling changeling-zealot changeling-marine
     changeling-marine-shield changeling-zergling changeling-zergling-wings)))

;; 1-for-1 parity with `true-combat-type-names` in `tools/audit-human-fairplay.rkt`
;; (includes burrowed Widow Mines/Lurkers/Roaches/Infestors and combat casters
;; counted in the FP-8b live combat denominator, while preserving NON-STRAGGLER-UNIT-SYMS).
(define TRUE-COMBAT-ARMY-SYMS-HT
  (for/hasheq ([s (in-list
                   '(zealot stalker adept sentry immortal phoenix void-ray voidray
                     oracle dark-templar colossus disruptor high-templar archon
                     carrier tempest mothership
                     marine marauder reaper hellion hellbat hellion-tank
                     widow-mine widow-mine-burrowed cyclone siege-tank siege-tank-sieged
                     viking viking-fighter viking-assault liberator liberator-ag banshee
                     ghost thor thor-ap battlecruiser
                     zergling zergling-burrowed baneling baneling-burrowed
                     roach roach-burrowed ravager ravager-burrowed
                     hydralisk hydralisk-burrowed mutalisk corruptor
                     infestor infestor-burrowed swarm-host swarm-host-mp
                     swarm-host-burrowed swarm-host-burrowed-mp
                     lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                     ultralisk ultralisk-burrowed brood-lord broodlord viper))])
    (values s #t)))

(define (normalize-unit-sym raw)
  (cond
    [(symbol? raw) raw]
    [(string? raw) (string->symbol (string-downcase raw))]
    [else 'unknown]))

(define MORPHING-COMBAT-COCOON-LIST
  '(baneling-cocoon ravager-cocoon lurker-egg lurker-mp-egg brood-lord-cocoon broodlord-cocoon))

(define CARGO-CARRIER-LIST
  '(medivac warp-prism warp-prism-phasing overlord-transport
    bunker nydus-network nydus-canal nydus-worm))

(define CARGO-CARRIER-HT
  (for/hasheq ([s (in-list CARGO-CARRIER-LIST)]) (values s #t)))

;; Canonical keys matching `FP-SYM-ALIAS` in `frame-perception.rkt` for O(1) zero-allocation
;; counting via `frame-perception-ally-total-counts` (no alias double-counting, zero building/tumor scan).
(define CANON-TRUE-COMBAT-ARMY-SYMS
  '(zealot stalker adept sentry immortal phoenix void-ray
    oracle dark-templar colossus disruptor high-templar archon
    carrier tempest mothership
    marine marauder reaper hellion hellbat hellion-tank
    widow-mine widow-mine-burrowed cyclone siege-tank siege-tank-sieged
    viking viking-assault liberator liberator-ag banshee
    ghost thor thor-ap battlecruiser
    zergling zergling-burrowed baneling baneling-burrowed
    roach roach-burrowed ravager ravager-burrowed
    hydralisk hydralisk-burrowed mutalisk corruptor
    infestor infestor-burrowed swarm-host swarm-host-burrowed
    lurker lurker-burrowed
    ultralisk ultralisk-burrowed brood-lord viper))

(define *live-combat-fp-cache* #f)
(define *live-combat-cnt-cache* 0)

(define (live-combat-army-count fp)
  (cond
    [(not (frame-perception? fp)) 0]
    [(eq? fp *live-combat-fp-cache*) *live-combat-cnt-cache*]
    [else
     (define tot-counts (frame-perception-ally-total-counts fp))
     (define by-tag (frame-perception-ally-by-tag fp))
     (define active-cnt
       (if (and (hash? tot-counts) (> (hash-count tot-counts) 0))
           (for/sum ([s (in-list CANON-TRUE-COMBAT-ARMY-SYMS)])
             (hash-ref tot-counts s 0))
           (let ([seen-tags (make-hasheqv)])
             (define by-tag-cnt
               (if (hash? by-tag)
                   (for/sum ([(t e) (in-hash by-tag)])
                     (define sym (normalize-unit-sym (rec-sym e)))
                     (cond
                       [(hash-has-key? TRUE-COMBAT-ARMY-SYMS-HT sym)
                        (when (> t 0) (hash-set! seen-tags t #t))
                        1]
                       [else 0]))
                   0))
             (define extra-combat-cnt
               (if (list? (frame-perception-ally-combat-units fp))
                   (for/sum ([u (in-list (frame-perception-ally-combat-units fp))])
                     (define t (rec-tag u))
                     (define sym (normalize-unit-sym (rec-sym u)))
                     (cond
                       [(and (> t 0) (hash-has-key? seen-tags t)) 0]
                       [(hash-has-key? TRUE-COMBAT-ARMY-SYMS-HT sym)
                        (when (> t 0) (hash-set! seen-tags t #t))
                        1]
                       [else 0]))
                   0))
             (+ by-tag-cnt extra-combat-cnt))))
     (define cocoon-cnt
       (for/sum ([cs (in-list MORPHING-COMBAT-COCOON-LIST)])
         (fp-ally-count fp cs)))
     (define any-carrier?
       (for/or ([cs (in-list CARGO-CARRIER-LIST)])
         (> (fp-ally-count fp cs) 0)))
     (define cargo-cnt
       (if (and any-carrier? (hash? by-tag))
           (let ([seen-pax-tags (make-hasheqv)])
             (for/sum ([(_t e) (in-hash by-tag)])
               (define csym (normalize-unit-sym (rec-sym e)))
               (define uh (and (hash-has-key? CARGO-CARRIER-HT csym) (rec-unit-hash e)))
               (cond
                 [(not (hash? uh)) 0]
                 [else
                  (define pax (hash-ref uh 'passengers #f))
                  (define c-taken (hash-ref uh 'cargo-space-taken 0))
                  (cond
                    [(and (list? pax) (pair? pax))
                     (for/sum ([p (in-list pax)])
                       (define ptag (rec-tag p))
                       (define psym (if (symbol? p) p (normalize-unit-sym (rec-sym p))))
                       (cond
                         [(and (> ptag 0) (or (hash-has-key? by-tag ptag) (hash-has-key? seen-pax-tags ptag))) 0]
                         [(and (not (eq? psym 'unknown)) (not (hash-has-key? TRUE-COMBAT-ARMY-SYMS-HT psym))) 0]
                         [else
                          (when (> ptag 0) (hash-set! seen-pax-tags ptag #t))
                          1]))]
                    [(and (real? c-taken) (> c-taken 0))
                     (quotient (add1 (inexact->exact (floor c-taken))) 2)] ; physics: 2 cargo per standard Gateway/Bio combat passenger
                    [else 0])])))
           0))
     (define total (+ active-cnt cocoon-cnt cargo-cnt))
     (set! *live-combat-fp-cache* fp)
     (set! *live-combat-cnt-cache* total)
     total]))

(define (sync-first-scout-tags! sb fp)
  (when (and (frame-perception? fp) (list? (frame-perception-ally-combat-units fp)))
    (for ([u (in-list (frame-perception-ally-combat-units fp))])
      (define sym (normalize-unit-sym (rec-sym u)))
      (define t (rec-tag u))
      (when (> t 0)
        (when (and (eq? sym 'reaper) (zero? (selection-batcher-first-reaper-tag sb)))
          (set-selection-batcher-first-reaper-tag! sb t))
        (when (and (eq? sym 'adept) (zero? (selection-batcher-first-adept-tag sb)))
          (set-selection-batcher-first-adept-tag! sb t))))))

(define (worker-tag-in-fp? fp t)
  (and (frame-perception? fp)
       (hash? (frame-perception-ally-by-tag fp))
       (let ([e (hash-ref (frame-perception-ally-by-tag fp) t #f)])
         (and e
              (memq (normalize-unit-sym (rec-sym e))
                    '(scv probe drone drone-burrowed mule))
              #t))))

(define (non-straggler-tag-in-fp? fp t)
  (and (frame-perception? fp)
       (hash? (frame-perception-ally-by-tag fp))
       (let ([e (hash-ref (frame-perception-ally-by-tag fp) t #f)])
         (and e
              (set-member? NON-STRAGGLER-UNIT-SYMS (normalize-unit-sym (rec-sym e)))))))

(define (first-scout-exempt-tag? sb fp t sym live-combat-cnt frame)
  (define is-first-reaper?
    (and (eq? sym 'reaper)
         (or (= t (selection-batcher-first-reaper-tag sb))
             (<= (fp-ally-count fp 'reaper) 1))))
  (define is-first-adept?
    (and (eq? sym 'adept)
         (or (= t (selection-batcher-first-adept-tag sb))
             (<= (fp-ally-count fp 'adept) 1))))
  (and (or is-first-reaper? is-first-adept?)
       (or (< live-combat-cnt AUDIT-COMBAT-ARMY-FLOOR)
           (and (<= frame FIRST-SCOUT-EXEMPT-MAX-FRAME)
                (or (< (selection-batcher-emitted-1u-8plus sb) 2) ; governor-param: allow initial opening scout waypoints
                    (<= (/ (+ (exact->inexact (selection-batcher-emitted-1u-8plus sb)) 1.0)
                           (+ (exact->inexact (selection-batcher-emitted-combat-8plus sb)) 1.0))
                        FAIRPLAY-STRAGGLER-MAX-FRAC))))))

(define (single-combat-straggler-tag? sb fp t live-combat-cnt frame)
  (and (>= live-combat-cnt MIN-ARMY-FOR-STRAGGLER-GUARD)
       (frame-perception? fp)
       (hash? (frame-perception-ally-by-tag fp))
       (let ([e (hash-ref (frame-perception-ally-by-tag fp) t #f)])
         (and e
              (let ([sym (normalize-unit-sym (rec-sym e))])
                (and (not (eq? sym 'unknown))
                     (not (set-member? NON-STRAGGLER-UNIT-SYMS sym))
                     (not (first-scout-exempt-tag? sb fp t sym live-combat-cnt frame))))))))

(define (build-placement-ability? ab-id)
  (or (<= 318 ab-id 333)
      (<= 880 ab-id 895)
      (<= 1152 ab-id 1167)
      (= ab-id 1768)))

;; Checks if live FramePerception unit hashes already show >= 80% of tags
;; executing the exact same order.
(define (batch-already-executing-in-fp? fp tags ab-id target-kind tx ty target-unit-tag
                                        [pt-bucket-tiles FAIRPLAY-EPM-POINT-BUCKET-TILES])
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
               (define eng-ords (hash-ref u 'orders '()))
               (define ord0 (and (pair? eng-ords) (hash? (car eng-ords)) (car eng-ords)))
               (define u-ab
                 (let ([top-ab (hash-ref u 'order-ability-id 0)]) ; physics: 0 null ability sentinel
                   (if (> top-ab 0) ; physics: positive SC2 ability-id
                       top-ab
                       (if ord0
                           (hash-ref ord0 'ability-id (hash-ref ord0 'ability_id 0)) ; physics: 0 null ability sentinel
                           0)))) ; physics: 0 null ability sentinel
               (define u-canon (sc2-canonical-order-ability u-ab))
               (define same-ab? (or (= u-ab ab-id) (equal? u-canon canon-want)))
               (cond
                 [(not same-ab?) 0] ; physics: 0 non-matching unit count
                 [(eq? target-kind 'unit)
                  (define u-tid
                    (let ([top-tid (hash-ref u 'order-target-id 0)]) ; physics: 0 null target-tag sentinel
                      (if (> top-tid 0) ; physics: positive SC2 target tag
                          top-tid
                          (if ord0
                              (hash-ref ord0 'target-id (hash-ref ord0 'target_tag 0)) ; physics: 0 null target-tag sentinel
                              0)))) ; physics: 0 null target-tag sentinel
                  (if (= u-tid target-unit-tag) 1 0)] ; physics: 1 matched vs 0 unmatched
                 [(eq? target-kind 'point)
                  (define ox
                    (or (hash-ref u 'order-target-x #f)
                        (and ord0 (hash-ref ord0 'target-x (hash-ref ord0 'tx #f)))))
                  (define oy
                    (or (hash-ref u 'order-target-y #f)
                        (and ord0 (hash-ref ord0 'target-y (hash-ref ord0 'ty #f)))))
                  (if (and (real? ox) (real? oy)
                           (<= (fairplay-dist2d ox oy tx ty) pt-bucket-tiles))
                      1 ; physics: 1 matched point-order unit
                      0)] ; physics: 0 unmatched point-order unit
                 [else 1])]))) ; physics: 1 matched no-target unit
        (>= (/ (exact->inexact matched) (exact->inexact (length tags)))
            ORDER-MATCH-FRAC-THRESHOLD)])]))

;; One squad shares the same split cadence for formation and dodge clicks.
(define (collapse-squad-point-group sb grp-sym ab-id queue? intents frame live-combat-cnt)
  (define prio (apply min (map intent-cmd-priority intents)))
  (define want-2box?
    (and (ormap intent-cmd-allow-2box-split? intents)
         (>= (length intents) 2))) ; physics: >= 2 intents required to form 2 lateral wings
  (define cd-ready?
    (>= (- frame (hash-ref (selection-batcher-squad-2box-last-frame sb) grp-sym -1000)) ; governor-param: initial ready sentinel
        FAIRPLAY-2BOX-SPLIT-CD-LOOPS))
  (define (admit-split? tags-a tags-b)
    (define min-wing-tags 4) ; governor-param: minimum tags per selection box
    (and cd-ready?
         (>= (length tags-a) min-wing-tags)
         (>= (length tags-b) min-wing-tags)
         (begin
           (hash-set! (selection-batcher-squad-2box-last-frame sb) grp-sym frame)
           #t)))
  (define (dodge? it) (eq? (intent-cmd-source it) 'tactical-dodge))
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
    [(ormap dodge? intents)
     ;; A blended exit can put the whole group inside the effect. Keep
     ;; exact clicks, giving both dodge wings precedence over routine moves.
     (define dodges (filter dodge? intents))
     (define primary (argmax (lambda (it) (length (intent-cmd-unit-tags it))) dodges))
     (define (same-point? a b)
       (and (fl= (intent-cmd-target-x a) (intent-cmd-target-x b))
            (fl= (intent-cmd-target-y a) (intent-cmd-target-y b))))
     (define (other? it) (not (same-point? it primary)))
     (define secondary (or (findf other? dodges) (findf other? intents)))
     (define (tags-at point)
       (canonical-sorted-tags
        (append-map intent-cmd-unit-tags (filter (lambda (it) (same-point? it point)) intents))))
     (define (click it tags)
       (cons (intent-cmd-priority it)
             (fairplay-unit-cmd ab-id 'point (intent-cmd-target-x it) (intent-cmd-target-y it)
                                0 tags queue?)))
     (define first-tags (tags-at primary))
     (define second-tags (and secondary (tags-at secondary)))
     (cond
       [(and want-2box? secondary
             (>= (fairplay-dist2d (intent-cmd-target-x primary) (intent-cmd-target-y primary)
                                  (intent-cmd-target-x secondary) (intent-cmd-target-y secondary))
                 FAIRPLAY-2BOX-MIN-SEP-TILES)
             (admit-split? first-tags second-tags))
        (list (click primary first-tags) (click secondary second-tags))]
       [else
        ;; With one click, leave unrelated movers on their current orders.
        (define other-dodge-tags (append-map intent-cmd-unit-tags (filter other? dodges)))
        (list (click primary (sort (append first-tags other-dodge-tags) <)))])]
    [(and want-2box? (>= span FAIRPLAY-2BOX-MIN-SEP-TILES))
     ;; Pick seed B as farthest from first-i, and seed A as farthest from seed B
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
     (define wing-a-tags
       (canonical-sorted-tags (append-map intent-cmd-unit-tags wing-a)))
     (define wing-b-tags
       (canonical-sorted-tags (append-map intent-cmd-unit-tags wing-b)))
     ;; Never split a 4..7-unit pack (or any squad where a wing has < 4 units) into < 4-unit sub-batches,
     ;; and never average opposite wings into the center of a Storm/Nova during cooldown!
     (cond
       [(admit-split? wing-a-tags wing-b-tags)
        (append (collapse-single-point-batch prio grp-sym ab-id queue? wing-a)
                (collapse-single-point-batch prio grp-sym ab-id queue? wing-b))]
       [else
        (define all-tags
          (canonical-sorted-tags (append wing-a-tags wing-b-tags)))
        (define chosen-wing
          (if (>= (length wing-a-tags) (length wing-b-tags))
              (if (pair? wing-a) wing-a intents)
              (if (pair? wing-b) wing-b intents)))
        (collapse-single-point-batch-with-tags prio ab-id queue? all-tags chosen-wing)])]
    [else
     (collapse-single-point-batch prio grp-sym ab-id queue? intents)]))

(define (collapse-single-point-batch-with-tags prio ab-id queue? all-tags coord-intents)
  (cond
    [(or (null? all-tags) (null? coord-intents)) '()]
    [else
     (define-values (wx wy wtot)
       (for/fold ([sx 0.0] [sy 0.0] [sw 0.0]) ([it (in-list coord-intents)])
         (define w (max 1.0 (exact->inexact (length (intent-cmd-unit-tags it))))) ; physics: >= 1.0 tag weight
         (values (fl+ sx (fl* w (intent-cmd-target-x it)))
                 (fl+ sy (fl* w (intent-cmd-target-y it)))
                 (fl+ sw w))))
     (define cx (fl/ wx (max 1.0 wtot))) ; physics: non-zero denominator
     (define cy (fl/ wy (max 1.0 wtot))) ; physics: non-zero denominator
     (list (cons prio (fairplay-unit-cmd ab-id 'point cx cy 0 all-tags queue?)))]))

(define (collapse-single-point-batch prio grp-sym ab-id queue? intents)
  (define all-tags
    (canonical-sorted-tags (append-map intent-cmd-unit-tags intents)))
  (collapse-single-point-batch-with-tags prio ab-id queue? all-tags intents))

(define (single-transport-record fp tags)
  (and (pair? tags) (null? (cdr tags)) (frame-perception? fp)
       (let* ([allies (frame-perception-ally-by-tag fp)]
              [rec (and (hash? allies) (hash-ref allies (car tags) #f))])
         (and (memq (rec-sym rec) '(warp-prism medivac overlord-transport)) rec))))

;; Coalesces validated intents into candidate `(cons priority fairplay-unit-cmd)` pairs.
;; Enforces:
;;   - One command per unit-tag per step (highest-priority intent wins tag ownership).
;;   - Archon morph (1766) exact 2-tag Templar pair chunking.
;;   - Squad-wide unioning for unit-targeted, no-target, and point move/attack commands.
(define (coalesce-intents-into-batches sb intents frame live-combat-cnt fp move-by-tag)
  ;; Sort by priority ascending (P0 first) so each unit tag is claimed once per tick
  (define sorted-intents
    (sort intents < #:key intent-cmd-priority))
  (define claimed-tags (mutable-seteqv))
  (define train-tags (mutable-seteqv))
  (define second-train-tags (mutable-seteqv))
  (define training-batches '())
  (define claimed-rally-tags (mutable-seteqv))
  (define claimed-post-build-gather-tags (mutable-seteqv))
  (define claimed-queued-hold-tags (mutable-seteqv))
  (define claimed-queued-pt-by-tag (make-hasheqv))
  (define build-prio-by-tag (make-hasheqv))
  (for ([bi (in-list sorted-intents)]
        #:when (and (not (intent-cmd-queue? bi))
                    (build-placement-ability? (intent-cmd-ability-id bi))))
    (define bp (intent-cmd-priority bi))
    (for ([bt (in-list (intent-cmd-unit-tags bi))])
      (unless (hash-has-key? build-prio-by-tag bt)
        (hash-set! build-prio-by-tag bt bp))))
  (define archon-tags '())
  (define archon-prio 2)
  (define archon-queue? #f)
  (define unit-tgt-groups (make-hash))
  (define none-tgt-groups (make-hash))
  (define squad-pt-groups (make-hash))
  (define queued-pt-buckets-rev '())
  (define spell-pt-list '())

  (for ([it (in-list sorted-intents)])
    (define ab-id (intent-cmd-ability-id it))
    ;; Structure rally updates (3690 RALLY_WORKERS / 3673 RALLY_UNITS), same-tick
    ;; post-build shift-queued HARVEST_GATHER (3666), and shift-queued multi-waypoint
    ;; route follow-ups (queue? = #t) do not collide with primary tag claims.
    (define post-build-queued-gather?
      (and (intent-cmd-queue? it)
           (harvest-gather-ability? ab-id)
           (ormap (lambda (t) (hash-has-key? build-prio-by-tag t))
                  (intent-cmd-unit-tags it))))
    (define shift-queued-waypoint?
      (and (intent-cmd-queue? it)
           (eq? (intent-cmd-target-kind it) 'point)
           (memv ab-id '(16 17 23 3674 3794 3795))))
    (define shift-queued-hold?
      (and (intent-cmd-queue? it)
           (eq? (intent-cmd-target-kind it) 'none)
           (= ab-id 18))) ; physics: SC2 HOLD_POSITION = 18
    (define train? (eq? (intent-cmd-source it) 'train-batch))
    (define active-claim-set
      (cond
        [(memv ab-id '(195 196 197 198 211 3673 3674 3690)) claimed-rally-tags]
        [train? (if (intent-cmd-queue? it) second-train-tags train-tags)]
        [post-build-queued-gather? claimed-post-build-gather-tags]
        [shift-queued-hold? claimed-queued-hold-tags]
        [else claimed-tags]))
    (define fresh-tags
      (if shift-queued-waypoint?
          (let ([itx (intent-cmd-target-x it)]
                [ity (intent-cmd-target-y it)])
            (for/list ([t (in-list (canonical-sorted-tags (intent-cmd-unit-tags it)))]
                       #:when (not (ormap (lambda (prev-pt)
                                            (<= (fairplay-dist2d itx ity (car prev-pt) (cdr prev-pt))
                                                PT-EUCLID-DEDUP-DIST-TILES))
                                          (hash-ref claimed-queued-pt-by-tag t '()))))
              (hash-update! claimed-queued-pt-by-tag t (lambda (ps) (cons (cons itx ity) ps)) '())
              t))
          ;; Training is an ordered list of paid slots. If only a prefix
          ;; fits, preserve the producer priority chosen by the planner.
          ;; The claim set below deduplicates each train slot as we go.
          (for/list ([t (in-list (if train? (intent-cmd-unit-tags it)
                                     (canonical-sorted-tags (intent-cmd-unit-tags it))))]
                     #:when (exact-positive-integer? t)
                     #:when (or (not train?) (not (set-member? claimed-tags t))
                                (set-member? train-tags t) (set-member? second-train-tags t))
                     #:when (if post-build-queued-gather?
                                (and (hash-has-key? build-prio-by-tag t)
                                     (not (set-member? active-claim-set t)))
                                (not (set-member? active-claim-set t))))
            (when train? (set-add! claimed-tags t))
            (set-add! active-claim-set t)
            t)))
    (when (pair? fresh-tags)
      (define eff-prio
        (if post-build-queued-gather?
            (apply max (intent-cmd-priority it)
                   (for/list ([t (in-list fresh-tags)])
                     (hash-ref build-prio-by-tag t 0))) ; physics: 0 highest priority sentinel
            (intent-cmd-priority it)))
      (define it*
        (struct-copy intent-cmd it
                     [priority eff-prio]
                     [unit-tags fresh-tags]))
      (cond
        ;; SC2 selects one producer per train command, including Larva. Price and admit
        ;; each paid slot independently, including a Reactor follow-up.
        [train?
         (for ([tag (in-list fresh-tags)])
           (define cmd (fairplay-unit-cmd ab-id 'none 0.0 0.0 0 (list tag) (intent-cmd-queue? it)))
           (set! training-batches (cons (cons eff-prio cmd) training-batches)))]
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
        ;;    preserve distinct (> 3.5t) shift-queued waypoints in sequence while coalescing
        ;;    non-queued fan-outs into 1 squad box (or <= 2 splash wings)
        [shift-queued-waypoint?
         (define grp-sym (intent-cmd-squad-or-group-id it*))
         (define itx (intent-cmd-target-x it*))
         (define ity (intent-cmd-target-y it*))
         (define matching-bucket
           (findf (lambda (bv)
                    (and (eq? (vector-ref bv 1) grp-sym)
                         (= (vector-ref bv 2) ab-id)
                         (<= (fairplay-dist2d (vector-ref bv 3) (vector-ref bv 4) itx ity)
                             PT-EUCLID-DEDUP-DIST-TILES)))
                  queued-pt-buckets-rev))
         (if matching-bucket
             (begin
               (vector-set! matching-bucket 0 (min (vector-ref matching-bucket 0) eff-prio))
               (vector-set! matching-bucket 5 (append (vector-ref matching-bucket 5) fresh-tags)))
             (set! queued-pt-buckets-rev
                   (cons (vector eff-prio grp-sym ab-id itx ity fresh-tags)
                         queued-pt-buckets-rev)))]
        [(and (eq? (intent-cmd-target-kind it*) 'point)
              (memv ab-id '(1 16 17 23 211 3673 3674 3794 3795)))
         ;; Remember only the winning request after per-tag arbitration.
         (when (and (memv ab-id '(1 16)) ; physics: point Smart and Move
                    (not (intent-cmd-queue? it*))
                    (memq (intent-cmd-source it*) '(tactical-viewport tactical-squad)))
           (for ([tag (in-list fresh-tags)]) (hash-set! move-by-tag tag it*)))
         ;; A camera move and a minimap move can have opposite safe exits.
         ;; Share a click only when those destinations already agree.
         (define individual-point
           ;; A separate support destination still shares the squad's
           ;; minimap cooldown. Never average it into the primary order.
           (and (or (current-free-camera?)
                    (eq? (intent-cmd-source it*) 'tactical-support)
                    (and (= ab-id 16) ; physics: SC2 Move
                         (not (intent-cmd-allow-2box-split? it*))
                         (or (single-transport-record fp fresh-tags)
                             (and (pair? fresh-tags) (null? (cdr fresh-tags))
                                  (independent-flight? fp (car fresh-tags))))))
                (cons (intent-cmd-target-x it*) (intent-cmd-target-y it*))))
         (define key (list (intent-cmd-squad-or-group-id it*) ab-id (intent-cmd-queue? it*) individual-point))
         (hash-set! squad-pt-groups key (cons it* (hash-ref squad-pt-groups key '())))]
        ;; 5. Point-targeted builds, Warp-Ins, and precision AoE spells: preserve distinct points,
        ;;    merging only identical 0.5t points
        [else
         (set! spell-pt-list (cons it* spell-pt-list))])))

  (define out (reverse training-batches))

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
    (define raw-tags (canonical-sorted-tags (append-map intent-cmd-unit-tags grp)))
    (define tags
      (if (and (harvest-gather-ability? ab-id)
               (> frame 336) ; physics: >336f preserves opening split while preventing 6+-on-1 single-patch clumps
               (> (length raw-tags) 5)) ; governor-param: cap single-resource gather click at <=4 workers when >=6 collide
          (take raw-tags 4) ; governor-param: <=4 workers per single mineral/gas gather click
          raw-tags))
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
    (set! out (append (collapse-squad-point-group sb grp-sym ab-id q? (reverse grp) frame live-combat-cnt) out)))

  ;; Emit distinct shift-queued waypoints in exact input order (WP2 -> WP3 -> ...)
  (for ([bv (in-list queued-pt-buckets-rev)])
    (define tags (canonical-sorted-tags (vector-ref bv 5)))
    (when (pair? tags)
      (set! out
            (cons (cons (vector-ref bv 0)
                        (fairplay-unit-cmd (vector-ref bv 2)
                                           'point
                                           (vector-ref bv 3)
                                           (vector-ref bv 4)
                                           0
                                           tags
                                           #t))
                  out))))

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

  (values out training-batches))

(define (canonicalize-pt-dedup-ability ab-id)
  (if (memv ab-id '(16 19 3666)) 16 ab-id)) ; physics: canonicalize Move/Scan-Move/Smart-Move point signature

(define (cmd-epm-signature cmd)
  (define tags (fairplay-unit-cmd-unit-tags cmd))
  (define tag-sig (if (<= (length tags) 8) tags (take tags 8))) ; pro-data: 8-tag selection prefix
  (define ab-id (fairplay-unit-cmd-ability-id cmd))
  (define tk (fairplay-unit-cmd-target-kind cmd))
  (define q? (fairplay-unit-cmd-queue? cmd))
  (case tk
    [(point)
     (define canon-pt-ab (canonicalize-pt-dedup-ability ab-id))
     (define bx (inexact->exact (round (/ (fairplay-unit-cmd-target-x cmd) FAIRPLAY-EPM-POINT-BUCKET-TILES))))
     (define by (inexact->exact (round (/ (fairplay-unit-cmd-target-y cmd) FAIRPLAY-EPM-POINT-BUCKET-TILES))))
     (list 'pt tag-sig canon-pt-ab bx by q?)]
    [(unit)
     (list 'u tag-sig ab-id (fairplay-unit-cmd-target-unit-tag cmd) q?)]
    [else
     (list 'n tag-sig ab-id q?)]))

(define (independent-flight? fp t)
  (and (frame-perception? fp)
       (let ([u (fp-ally-unit-by-tag fp t)])
         (and u (or (fragile-flyer-type? (normalize-unit-sym (rec-sym u)))
                    (flyer-scout-tag-in-fp? fp t))))))

(define (flyer-scout-tag-in-fp? fp t)
  (and (frame-perception? fp)
       (hash? (frame-perception-ally-by-tag fp))
       (let ([e (hash-ref (frame-perception-ally-by-tag fp) t #f)])
         (and e
              (memq (normalize-unit-sym (rec-sym e))
                    '(overlord overseer overseer-siege-mode observer observer-siege-mode))
              #t))))

(define (lookup-unit-xy-in-fp fp t)
  (if (and (frame-perception? fp) (hash? (frame-perception-ally-by-tag fp)))
      (let ([e (hash-ref (frame-perception-ally-by-tag fp) t #f)])
        (if e (rec-xy e) (values 0.0 0.0 #f)))
      (values 0.0 0.0 #f)))

;; Per-unit point dedup:
;;   - Active combat squads (`combat-pt? = #t`): zero spatial 3.5t lockout! Suppresses ONLY
;;     exact <= 0.35t stationary same-ability polling jitter so > 0.35t arc-steering,
;;     concave wraps, splash dodges, and Move <-> Attack stutter-steps ALWAYS fire.
;;   - 'nova-ball: 0.75t / 4f min-gap fine steering.
;;   - Scouts / workers / shift-queued routes: 3.5t (3.0t worker evac) + 64-loop backoff
;;     for non-combat flyer scouts pinned against map borders.
(define (pt-cmd-redundant-by-unit-euclid? sb fp tags ab-id tx ty frame dedup-loops
                                          [nova-ball? #f]
                                          [queue? #f]
                                          [combat-pt? #f])
  (define unit-pt-ht (selection-batcher-unit-last-pt-cmd-ht sb))
  (define canon-ab (canonicalize-pt-dedup-ability ab-id))
  (and (pair? tags)
       (for/and ([t (in-list tags)])
         (define rec (hash-ref unit-pt-ht t #f))
         (and (vector? rec)
              (= (vector-ref rec 1) canon-ab)
              (let ([dt (- frame (vector-ref rec 0))]
                    [prev-tx (vector-ref rec 2)]
                    [prev-ty (vector-ref rec 3)])
                (cond
                  [nova-ball?
                   (or (< dt NOVA-BALL-STEER-MIN-GAP-LOOPS)
                       (and (< dt dedup-loops)
                            (<= (fairplay-dist2d tx ty prev-tx prev-ty)
                                NOVA-BALL-STEER-DEDUP-DIST-TILES)))]
                  [combat-pt?
                   (and (< dt dedup-loops)
                        (<= (fairplay-dist2d tx ty prev-tx prev-ty)
                            (if (< dt 8) ; physics: 8f (357ms) SC2 weapon turn + damage_point windup window
                                1.5 ; physics: <=1.5t sub-windup centroid drift guard (>1.5t dodges fire at 4f)
                                COMBAT-PT-JITTER-DEDUP-DIST-TILES)))]
                  [queue?
                   ;; Distinct (> 3.5t) shift-queued waypoints are NEVER suppressed by pinned-flyer or EUCLID dedup
                   (and (< dt dedup-loops)
                        (<= (fairplay-dist2d tx ty prev-tx prev-ty) PT-EUCLID-DEDUP-DIST-TILES))]
                  [else
                   (define pt-dedup-r
                     (if (and (= canon-ab 16) (worker-tag-in-fp? fp t)) ; physics: SC2 MOVE=16 worker-evac safe destination shift >3.0t passes
                         WORKER-PT-DEDUP-DIST-TILES
                         PT-EUCLID-DEDUP-DIST-TILES))
                   (or (and (< dt dedup-loops)
                            (<= (fairplay-dist2d tx ty prev-tx prev-ty) pt-dedup-r))
                       (and (= canon-ab 16) ; physics: SC2 MOVE
                            (> dt 0)
                            (<= dt PINNED-FLYER-MOVE-SUPPRESS-LOOPS)
                            (vector-ref rec 6)
                            (flyer-scout-tag-in-fp? fp t)
                            (let-values ([(ux uy uok?) (lookup-unit-xy-in-fp fp t)])
                              (and uok?
                                   (let* ([prev-ux (vector-ref rec 4)]
                                          [prev-uy (vector-ref rec 5)]
                                          [moved (fairplay-dist2d ux uy prev-ux prev-uy)]
                                          [v1x (fl- prev-tx prev-ux)]
                                          [v1y (fl- prev-ty prev-uy)]
                                          [n1 (flsqrt (fl+ (fl* v1x v1x) (fl* v1y v1y)))]
                                          [v2x (fl- tx ux)]
                                          [v2y (fl- ty uy)]
                                          [n2 (flsqrt (fl+ (fl* v2x v2x) (fl* v2y v2y)))])
                                     (and (fl< moved PINNED-FLYER-MOVED-EPS)
                                          (fl> n1 PINNED-FLYER-MOVED-EPS)
                                          (fl> n2 PINNED-FLYER-MOVED-EPS)
                                          (fl> (fl/ (fl+ (fl* v1x v2x) (fl* v1y v2y))
                                                    (fl* n1 n2))
                                               PINNED-FLYER-DIR-COS-MIN)))))))]))))))

(define (siege-unit-target-fire-tag-in-fp? fp t)
  (and (frame-perception? fp)
       (hash? (frame-perception-ally-by-tag fp))
       (let ([e (hash-ref (frame-perception-ally-by-tag fp) t #f)])
         (and e
              (memq (normalize-unit-sym (rec-sym e))
                    '(siege-tank-sieged liberator-ag))
              #t))))

(define (unit-within-dist-in-fp? fp t tx ty max-dist)
  (and (frame-perception? fp)
       (hash? (frame-perception-ally-by-tag fp))
       (let ([e (hash-ref (frame-perception-ally-by-tag fp) t #f)])
         (and e
              (let-values ([(ux uy ok?) (rec-xy e)])
                (and ok? (<= (fairplay-dist2d ux uy tx ty) max-dist)))))))

;; Coalesces small combat Move/Attack batches (1..3-tag within 24.0t on 4..7-unit
;; packs so 3+2 or 3+3 never split; 1..3-tag within 12.0t when army >= 8) into
;; compatible same-step combat batches.
(define (coalesce-same-step-stragglers sb fp batches tag->group-ht live-combat-cnt frame)
  (cond
    [(< live-combat-cnt MIN-ARMY-FOR-STRAGGLER-GUARD) batches]
    [else
     (define step-combat-tags
       (for/fold ([s (seteqv)]) ([prio+cmd (in-list batches)])
         (define cmd (cdr prio+cmd))
         (define ab-id (fairplay-unit-cmd-ability-id cmd))
         (if (and (eq? (fairplay-unit-cmd-target-kind cmd) 'point)
                  (combat-move-or-attack-ability? ab-id))
             (for/fold ([s2 s]) ([t (in-list (fairplay-unit-cmd-unit-tags cmd))])
               (if (and (not (set-member? NON-STRAGGLER-RALLY-GROUPS
                                          (hash-ref tag->group-ht t 'default)))
                        (single-combat-straggler-tag? sb fp t live-combat-cnt frame))
                   (set-add s2 t)
                   s2))
             s)))
     (define step-combat-cnt (set-count step-combat-tags))
     (define small-pack-4to7?
       (or (<= live-combat-cnt 7) ; governor-param: 4..7 live combat army small pack
           (<= 4 step-combat-cnt 7))) ; governor-param: 4..7 on-screen combat tags commanded this step
     (define max-small-tags 3) ; governor-param: merge 1..3-tag sub-batches across 4+ combat packs
     (define merge-radius
       (if small-pack-4to7?
           FAIRPLAY-VIEWPORT-WIDTH
           SMALL-BATCH-8PLUS-COALESCE-TILES))
     (define-values (stragglers others)
       (partition
        (lambda (prio+cmd)
          (define cmd (cdr prio+cmd))
          (define tags (fairplay-unit-cmd-unit-tags cmd))
          (define ab-id (fairplay-unit-cmd-ability-id cmd))
          (define tk (fairplay-unit-cmd-target-kind cmd))
          (and (<= 1 (length tags) max-small-tags)
               (eq? tk 'point)
               (combat-move-or-attack-ability? ab-id)
               (let ([grp (hash-ref tag->group-ht (car tags) 'default)])
                 (not (set-member? NON-STRAGGLER-RALLY-GROUPS grp)))
               (for/and ([t (in-list tags)])
                 (single-combat-straggler-tag? sb fp t live-combat-cnt frame))))
        batches))
     (cond
       [(null? stragglers) batches]
       [else
        (define host-vec (list->vector others))
        (define host-len (vector-length host-vec))
        (define leftover-stragglers '())

        (for ([sc (in-list stragglers)])
          (define s-prio (car sc))
          (define s-cmd (cdr sc))
          (define s-tags (fairplay-unit-cmd-unit-tags s-cmd))
          (define u0-tag (car s-tags))
          (define s-grp (hash-ref tag->group-ht u0-tag 'default))
          (define s-ab (fairplay-unit-cmd-ability-id s-cmd))
          (define s-tk (fairplay-unit-cmd-target-kind s-cmd))
          (define s-tx (fairplay-unit-cmd-target-x s-cmd))
          (define s-ty (fairplay-unit-cmd-target-y s-cmd))
          (define s-q? (fairplay-unit-cmd-queue? s-cmd))

          (define s-has-colossus?
            (and (frame-perception? fp)
                 (> (fp-ally-count fp 'colossus) 0)
                 (hash? (frame-perception-ally-by-tag fp))
                 (ormap (lambda (st)
                          (define e (hash-ref (frame-perception-ally-by-tag fp) st #f))
                          (and e (eq? (normalize-unit-sym (rec-sym e)) 'colossus)))
                        s-tags)))
          ;; Find nearest compatible host batch within `merge-radius` in `host-vec`
          (define best-idx #f)
          (define best-dist +inf.0)
          (for ([idx (in-range host-len)])
            (define hc (vector-ref host-vec idx))
            (define h-cmd (cdr hc))
            (define h-tags (fairplay-unit-cmd-unit-tags h-cmd))
            (define h-ab (fairplay-unit-cmd-ability-id h-cmd))
            (define h-tk (fairplay-unit-cmd-target-kind h-cmd))
            (define h-tx (fairplay-unit-cmd-target-x h-cmd))
            (define h-ty (fairplay-unit-cmd-target-y h-cmd))
            (define h-grp (if (pair? h-tags) (hash-ref tag->group-ht (car h-tags) 'default) 'default))
            (when (and (combat-move-or-attack-ability? h-ab)
                       (eq? (fairplay-unit-cmd-queue? h-cmd) s-q?)
                       (eq? h-tk 'point)
                       (not (set-member? NON-STRAGGLER-RALLY-GROUPS h-grp))
                       (not (ormap (lambda (st) (memv st h-tags)) s-tags))
                       (not (ormap (lambda (ht) (worker-tag-in-fp? fp ht)) h-tags))
                       (not (ormap (lambda (ht) (non-straggler-tag-in-fp? fp ht)) h-tags))
                       (or (= h-ab s-ab)
                           (and (not (eq? s-grp h-grp))
                                (memv s-ab '(1 16 17 23))
                                (memv h-ab '(1 16 17 23))))
                       (or (not (eq? h-tk 'unit))
                           (eq? s-tk 'unit)
                           (for/and ([st (in-list s-tags)])
                             (unit-within-dist-in-fp? fp st h-tx h-ty LOCAL-UNIT-COALESCE-DIST))))
              (define d (fairplay-dist2d s-tx s-ty h-tx h-ty))
              (define eff-r
                (if (and s-has-colossus? (= s-ab 16))
                    (min merge-radius 3.5) ; physics: <= 3.5t co-located merge preserves rear-leashed Colossus MOVE(16) against forward dive merge
                    merge-radius))
              (when (and (<= d eff-r)
                         (< d best-dist))
                (set! best-dist d)
                (set! best-idx idx))))

          (cond
            [best-idx
             (define hc (vector-ref host-vec best-idx))
             (define h-cmd (cdr hc))
             (define merged-tags
               (canonical-sorted-tags (append s-tags (fairplay-unit-cmd-unit-tags h-cmd))))
             (vector-set! host-vec best-idx
                          (cons (min (car hc) s-prio)
                                (struct-copy fairplay-unit-cmd h-cmd [unit-tags merged-tags])))]
            [else
             ;; Try merging with an earlier unmatched small batch within `merge-radius`
             (define peer-idx
               (let loop ([ls leftover-stragglers] [k 0])
                 (cond
                   [(null? ls) #f]
                   [else
                    (define pc (cdar ls))
                    (define p-tags (fairplay-unit-cmd-unit-tags pc))
                    (define p-grp (if (pair? p-tags) (hash-ref tag->group-ht (car p-tags) 'default) 'default))
                    (define p-ab (fairplay-unit-cmd-ability-id pc))
                    (define p-tk (fairplay-unit-cmd-target-kind pc))
                    (define p-tx (fairplay-unit-cmd-target-x pc))
                    (define p-ty (fairplay-unit-cmd-target-y pc))
                    (define eff-peer-r
                      (if (and s-has-colossus? (= s-ab 16))
                          (min merge-radius 3.5) ; physics: <= 3.5t co-located merge preserves rear-leashed Colossus MOVE(16)
                          merge-radius))
                    (if (and (eq? (fairplay-unit-cmd-queue? pc) s-q?)
                             (eq? p-tk 'point)
                             (eq? s-tk 'point)
                             (or (= p-ab s-ab)
                                 (and (not (eq? s-grp p-grp))
                                      (memv s-ab '(1 16 17 23))
                                      (memv p-ab '(1 16 17 23))))
                             (<= (fairplay-dist2d s-tx s-ty p-tx p-ty) eff-peer-r))
                        k
                        (loop (cdr ls) (add1 k)))])))
             (cond
               [peer-idx
                (define peer-entry (list-ref leftover-stragglers peer-idx))
                (define pc (cdr peer-entry))
                (define p-tags (fairplay-unit-cmd-unit-tags pc))
                (define p-ab (fairplay-unit-cmd-ability-id pc))
                (define merged-ab (if (or (= s-ab 23) (= p-ab 23)) 23 (if (or (= s-ab 16) (= p-ab 16)) 16 s-ab))) ; physics: prefer Attack (23) then Move (16) when merging wings
                (define merged-tags (canonical-sorted-tags (append s-tags p-tags)))
                (define ws (exact->inexact (length s-tags)))
                (define wp (exact->inexact (length p-tags)))
                (define wsum (fl+ ws wp))
                (define cx (fl/ (fl+ (fl* ws s-tx) (fl* wp (fairplay-unit-cmd-target-x pc))) wsum))
                (define cy (fl/ (fl+ (fl* ws s-ty) (fl* wp (fairplay-unit-cmd-target-y pc))) wsum))
                (define merged-entry
                  (cons (min (car peer-entry) s-prio)
                        (fairplay-unit-cmd merged-ab 'point cx cy 0 merged-tags s-q?)))
                (set! leftover-stragglers
                      (for/list ([e (in-list leftover-stragglers)] [k (in-naturals)]
                                 #:unless (= k peer-idx))
                        e))
                (cond
                  [(> (length merged-tags) max-small-tags)
                   (set! host-vec (vector-append host-vec (vector merged-entry)))
                   (set! host-len (vector-length host-vec))]
                  [else
                   (set! leftover-stragglers (cons merged-entry leftover-stragglers))])]
               [else
                (set! leftover-stragglers (cons sc leftover-stragglers))])]))

        (append (vector->list host-vec) (reverse leftover-stragglers))])]))

(define (sync-fp4a-anchors! sb fp)
  (define param-in-place (current-fairplay-fp4a-built-in-place-th-pts))
  (define param-haz (current-fairplay-fp4a-hazard-pts))
  (cond
    [param-in-place
     (values param-in-place (if (list? param-haz) param-haz '()))]
    [else
     (define bht (hash-ref! SB-TH-BIRTH-XY-HT sb (lambda () (make-hasheqv))))
     (define fp-in-place
       (if (and (frame-perception? fp) (list? (frame-perception-ally-ths fp)))
           (for/fold ([acc '()]) ([th (in-list (frame-perception-ally-ths fp))])
             (define u (rec-unit-hash th))
             (define tid (rec-tag th))
             (define-values (thx thy ok?) (rec-xy th))
             (define fly?
               (and (hash? u)
                    (or (eq? (hash-ref u 'flying? #f) #t)
                        (eq? (hash-ref u 'is-flying #f) #t)
                        (eq? (hash-ref u 'in-transit? #f) #t))))
             (when (and (> tid 0) ok? (not fly?))
               (hash-ref! bht tid (lambda () (cons thx thy))))
             (define bp
               (if (hash? u) (exact->inexact (hash-ref u 'build-progress 1.0)) 1.0))
             (define bpt (if (> tid 0) (hash-ref bht tid #f) (and ok? (cons thx thy))))
             (if (and ok? (not fly?) (>= bp 0.85) bpt ; pro-data: >=0.85 nearly-ready built-in-place TownHall
                      (<= (fairplay-dist2d thx thy (car bpt) (cdr bpt)) 3.0)) ; physics: <=3.0t birth-pinned pad
                 (cons bpt acc)
                 acc))
           '()))
     (define fp-eths
       (if (and (frame-perception? fp) (list? (frame-perception-enemy-ths fp)))
           (for/fold ([acc '()]) ([eth (in-list (frame-perception-enemy-ths fp))])
             (define-values (ex ey ok?) (rec-xy eth))
             (if ok? (cons (cons ex ey) acc) acc))
           '()))
     (values fp-in-place (if (pair? param-haz) (append param-haz fp-eths) fp-eths))]))

(define (enemy-unit-smart-target? fp ttag)
  (and (> ttag 0) ; physics: positive SC2 unit tag
       (frame-perception? fp)
       (hash? (frame-perception-enemy-by-tag fp))
       (hash-has-key? (frame-perception-enemy-by-tag fp) ttag)))

(define (resource-unit-smart-target? fp ttag)
  (and (> ttag 0) ; physics: positive SC2 resource tag
       (not (enemy-unit-smart-target? fp ttag))
       (or (not (and (frame-perception? fp)
                     (hash? (frame-perception-ally-by-tag fp))
                     (hash-has-key? (frame-perception-ally-by-tag fp) ttag)))
           (let ([e (hash-ref (frame-perception-ally-by-tag fp) ttag #f)])
             (and e
                  (memq (normalize-unit-sym (rec-sym e))
                        '(refinery refinery-rich assimilator assimilator-rich extractor extractor-rich))
                  #t)))))

(define (mineral-patch-target-in-fp? fp ttag)
  (and (> ttag 0) ; physics: positive SC2 mineral patch tag
       (not (enemy-unit-smart-target? fp ttag))
       (not (and (frame-perception? fp)
                 (hash? (frame-perception-ally-by-tag fp))
                 (hash-has-key? (frame-perception-ally-by-tag fp) ttag)))))

(define (fp4a-gather-target-illegal? tx ty in-place-th-pts hazard-pts)
  (and (or (not (fl= tx 0.0)) (not (fl= ty 0.0)))
       (pair? hazard-pts)
       (ormap (lambda (hp)
                (<= (fairplay-dist2d tx ty (car hp) (cdr hp)) 19.0)) ; physics: <=19.0t enemy/fogged-reloc pad (>18.0t FP-4a bound)
              hazard-pts)
       (not (and (pair? in-place-th-pts)
                 (ormap (lambda (bp)
                          (<= (fairplay-dist2d tx ty (car bp) (cdr bp)) 14.0)) ; physics: <=14.0t built-in-place own TH (<15.0t FP-4a bound)
                        in-place-th-pts)))))

;; Price the selection that leads to a raw command. A type-specific ability
;; can use subgroup focus (Tab). For Move or Attack, use the portrait panel
;; to isolate that type instead. Neither operation picks an arbitrary subset
;; of Marines. Count extra Shift-clicks for unwanted members of a kept type.
;; Cache each union of the ten hotkeys once per step, including overlaps.
(define (make-remote-selection-cost sb fp in-view?)
  (define groups (selection-batcher-control-groups sb))
  (define by-tag (frame-perception-ally-by-tag fp))
  (define (kind tag) (rec-sym (hash-ref by-tag tag #f)))
  (define slots (make-hasheqv))
  (for ([(members slot) (in-indexed (in-vector groups))])
    (for ([tag (in-list members)])
      (hash-update! slots tag (lambda (s) (cons slot s)) '())))
  (define unions (make-hash))
  (define (counts tags)
    (define c (make-hash))
    (for ([tag (in-list tags)]) (hash-update! c (kind tag) add1 0))
    c)
  (define (union-counts keys)
    (hash-ref! unions keys
      (lambda ()
        (counts (set->list
                 (for*/seteqv ([k (in-list keys)] [tag (in-list (vector-ref groups k))])
                   tag))))))
  (lambda (tags)
    (define remote
      (for/list ([t (in-list tags)] #:when (and (hash-has-key? slots t) (not (in-view? t)))) t))
    (cond
      [(null? remote) 1] ; local selection or a special route such as Larvae
      [else
       (define common
         (for/list ([k (in-list (hash-ref slots (car remote)))]
                    #:when (for/and ([t (in-list remote)]) (memv k (hash-ref slots t))))
           (list k)))
       (define (cost keys)
         (define all (union-counts keys))
         (define inside
           (filter (lambda (t) (ormap (lambda (k) (memv k keys)) (hash-ref slots t '()))) tags))
         (define kept (counts inside))
         (define other-types (- (hash-count all) (hash-count kept)))
         (define edits
           (cond
             [(and (null? (cdr inside)) (or (positive? other-types)
                                             (> (hash-ref all (kind (car inside))) 1))) 1]
             [else
              (+ (if (= (hash-count kept) 1) (min 1 other-types) other-types)
                 (for/sum ([(type n) (in-hash kept)]) (- (hash-ref all type) n)))]))
         ;; Shift-add any visible actors outside the recalled groups.
         (+ (length keys) edits (if (= (length tags) (length inside)) 0 1)))
       ;; Shift-recalling two saved wings may be cheaper than removing
       ;; every unrelated Marine from their shared army key.
       (define combined
         (sort (remove-duplicates
                (for/list ([t (in-list remote)]) (car (hash-ref slots t)))) <))
       (define choices (if (member combined common) common (cons combined common)))
       ;; A spare key can duplicate a unit already on its escort's key.
       ;; Try the keys covering the most requested units, including visible
       ;; escorts. Compare the full cost since extra portraits can erase
       ;; the saving. The number of hotkeys is fixed.
       (define overlap
         (and (pair? (cdr remote))
              (for/or ([t (in-list remote)]) (pair? (cdr (hash-ref slots t))))
              (let ([hits (make-vector (vector-length groups) 0)])
                (for* ([t (in-list tags)] [k (in-list (hash-ref slots t '()))])
                  (vector-set! hits k (add1 (vector-ref hits k))))
                (sort (remove-duplicates
                       (for/list ([t (in-list remote)])
                         (argmax (lambda (k) (vector-ref hits k)) (hash-ref slots t)))) <))))
       (apply min (map cost (if (and overlap (not (member overlap choices)))
                                (cons overlap choices) choices)))])))

(define (stim-type cmd)
  (case (fairplay-unit-cmd-ability-id cmd)
    [(380) 'marine] ; sc2-constant: Marine Stim
    [(253) 'marauder] ; sc2-constant: Marauder Stim
    [else #f]))

;; Only the matching form can take each mode command. Generic Burrow
;; can affect other types, so it still needs an isolated selection.
(define (mode-subgroup? cmd type)
  (case (fairplay-unit-cmd-ability-id cmd)
    [(388) (eq? type 'siege-tank)] ; sc2-constant: Siege Mode
    [(390) (eq? type 'siege-tank-sieged)] ; sc2-constant: Unsiege
    [(1528) (eq? type 'warp-prism)] ; sc2-constant: Phasing Mode
    [(1530) (eq? type 'warp-prism-phasing)] ; sc2-constant: Transport Mode
    [(2095) (eq? type 'widow-mine)] ; sc2-constant: Burrow Mine
    [(2097) (eq? type 'widow-mine-burrowed)] ; sc2-constant: Unburrow Mine
    [(2108) (memq type '(lurker lurker-mp))] ; sc2-constant: Burrow Lurker
    [(2110) (memq type '(lurker-burrowed lurker-mp-burrowed))] ; sc2-constant: Unburrow Lurker
    [else #f]))

;; A type-specific command leaves the rest of the selection intact.
;; With more than two types, isolating a portrait is cheaper than
;; budgeting a full Tab cycle without knowing the subgroup order.
(define (subgroup-selection sb fp cmd training-batches ordinary-cost)
  (define tags (fairplay-unit-cmd-unit-tags cmd))
  (define (kind t) (normalize-unit-sym (rec-sym (fp-ally-unit-by-tag fp t))))
  (define type (kind (car tags)))
  (define tab?
    (and (eq? (fairplay-unit-cmd-target-kind cmd) 'none)
         (or (eq? (stim-type cmd) type)
             (mode-subgroup? cmd type)
             (and (packable-producer? type)
                  (for/or ([p (in-list training-batches)]) (eq? cmd (cdr p)))))))
  (define (complete? members one-tab?)
    (and (not (eq? type 'unknown))
         (> (length members) (length tags))
         (let-values ([(ours rest) (partition (lambda (t) (eq? type (kind t))) members)])
           (and (equal? tags ours)
                (let ([other (kind (car rest))])
                  (for/and ([t (in-list rest)])
                    (define k (kind t))
                    (and (not (eq? k 'unknown)) (or (not one-tab?) (eq? other k)))))))))
  (define active (selection-batcher-active-selection-tags sb))
  (cond
    [(and tab? (complete? active #t))
     (values active type (if (eq? type (selection-batcher-focused-type sb)) 1 2))]
    [(and (> ordinary-cost 2) (complete? active #f))
     (values tags #f 2)] ; physics: isolate by portrait, then issue the order
    [else
     (define recalled
       (and tab? (>= ordinary-cost 3) ; physics: recall, Tab, command
            (for/first ([members (in-vector (selection-batcher-control-groups sb))]
                        #:when (complete? members #t)) members)))
     (if recalled (values recalled type 3) (values tags #f ordinary-cost))]))

;; The wire needs separate Stim orders for Marines and Marauders. When
;; both groups paid for a fresh selection, those four events also cover
;; a box, two ability presses and Tab. Keep the box for the hotkey only
;; if the orders covered every visible member exactly once.
(define (stim-box? sb fp admitted box)
  (define costs (selection-batcher-apm-event-log sb))
  (and (pair? (cdr admitted)) (frame-perception? fp)
       (let* ([a (car admitted)] [b (cadr admitted)]
              [type-a (stim-type a)] [type-b (stim-type b)])
         (and type-a type-b (not (eq? type-a type-b))
              (= (cdar costs) 2) (= (cdadr costs) 2) ; physics: selection and ability
              (equal? box (sort (append (fairplay-unit-cmd-unit-tags a)
                                        (fairplay-unit-cmd-unit-tags b)) <))
              (for/and ([cmd (in-list (list a b))])
                (and (eq? (fairplay-unit-cmd-target-kind cmd) 'none)
                     (not (fairplay-unit-cmd-queue? cmd))
                     (for/and ([t (in-list (fairplay-unit-cmd-unit-tags cmd))])
                       (eq? (rec-sym (fp-ally-unit-by-tag fp t)) (stim-type cmd)))))))))

;; Keep the full army on its usual key. If it spans several views, save a
;; local selection on a vacant non-stealing hotkey. Regular bindings
;; reclaim the slot when they need it. Never borrow a
;; populated key, or add a remote member to the box.
(define (save-visible-wing! sb in-view? room live-combat-cnt fp admitted)
  (define cgs (selection-batcher-control-groups sb))
  (define wings (selection-batcher-wing-keys sb))
  (define active (selection-batcher-active-selection-tags sb))
  (define key
    (for/first ([k (in-list '(8 7 6 5))] #:when (null? (vector-ref cgs k))) k)) ; governor-param: non-stealing slots
  (and key (pair? active) (in-view? (car active))
       (for/or ([parent (in-list '(1 3 0))]) ; governor-param: army, home defense, reinforcements
         (define members (vector-ref cgs parent))
         (and (memv (car active) members)
              (let* ([box (filter in-view? members)]
                     [cost (if (or (equal? box active) (stim-box? sb fp admitted box))
                               1 2)]) ; physics: optional box + hotkey
                (and (<= cost room) (pair? box) (pair? (cdr box))
                     (or (< (length box) (length members))
                         ;; The first front visited may still be the entire
                         ;; army key. Keep its hotkey as the others join.
                         (and (= parent 1) (< (length box) live-combat-cnt)))
                     (let ([visible (list->seteqv box)])
                       (for/and ([k (in-hash-keys wings)])
                         (not (ormap (lambda (tag) (set-member? visible tag)) (vector-ref cgs k)))))
                     (begin
                       (hash-set! wings key parent)
                       (vector-set! cgs key box)
                       (set-selection-batcher-active-selection-tags! sb box)
                       (set-selection-batcher-focused-type! sb #f)
                       cost)))))))

;; Main selection-batcher step: filters illegal harvest/decel tricks, coalesces into
;; multi-unit batches, deduplicates against live orders & 16-loop EPM window, and
;; admits batches strictly inside rolling 60s APM/EPM and 5s burst budgets.
(define (step-selection-batcher! sb profile fp frame locality-admitted-intents
                                 #:in-view? [in-view? #f])
  ;; Rewind safety
  (when (and (pair? (selection-batcher-apm-event-log sb))
             (< frame (caar (selection-batcher-apm-event-log sb))))
    (reset-selection-batcher! sb))

  (prune-budget-windows! sb frame)
  (sync-first-scout-tags! sb fp)
  (define free? (current-free-camera?))
  (define selection-cost #f)
  (define live-combat-cnt (live-combat-army-count fp))

  ;; Track move/build intents happening in this very step so same-step queued Move->Gather/Build is blocked
  (define move-tags-this-step (mutable-seteqv))
  (for ([it (in-list locality-admitted-intents)]
        #:when (or (move-or-hold-ability? (intent-cmd-ability-id it))
                   (and (= (intent-cmd-ability-id it) 1) ; physics: AbilityId.SMART = 1 point-target move
                        (eq? (intent-cmd-target-kind it) 'point))))
    (for ([t (in-list (intent-cmd-unit-tags it))])
      (set-add! move-tags-this-step t)))

  ;; 1. Filter out banned harvest/deceleration/self-push/drill-stack tricks BEFORE coalescing
  (define-values (fp4a-in-place-th-pts fp4a-hazard-pts)
    (sync-fp4a-anchors! sb fp))
  (define worker-mb-ht (selection-batcher-worker-move-build-frame sb))
  (define worker-gather-ht (selection-batcher-worker-last-gather-frame sb))
  (define gather-tags-this-step (mutable-seteqv))
  (define tag->group-ht (make-hasheqv))
  (define support-tags (mutable-seteqv))
  (define tag->prio-ht (make-hasheqv))
  (define escape-tags (mutable-seteqv))
  (define legal-intents
    (for/fold ([acc '()]) ([it (in-list locality-admitted-intents)])
      (define ab-id (intent-cmd-ability-id it))
      (define grp-id (intent-cmd-squad-or-group-id it))
      (define prio (intent-cmd-priority it))
      ;; Preserve escape clicks after coalescing without exempting unrelated squads.
      (define escape? (memq (intent-cmd-source it) '(urgent-retreat disengage-retreat tactical-dodge)))
      (for ([t (in-list (intent-cmd-unit-tags it))])
        (when escape? (set-add! escape-tags t))
        (define prev-p (hash-ref tag->prio-ht t #f))
        (when (or (not prev-p)
                  (< prio prev-p)
                  (and (= prio prev-p) (eq? grp-id 'nova-ball)))
          (cond [(eq? (intent-cmd-source it) 'tactical-support) (set-add! support-tags t)]
                [prev-p (set-remove! support-tags t)])
          (hash-set! tag->prio-ht t prio)
          (hash-set! tag->group-ht t grp-id)))
      (define unit-smart-cmd?
        (and (= ab-id 1) ; physics: AbilityId.SMART = 1 right-click unit target
             (eq? (intent-cmd-target-kind it) 'unit)))
      (define resource-smart-cmd?
        (and unit-smart-cmd?
             (resource-unit-smart-target? fp (intent-cmd-target-unit-tag it))))
      (cond
        ;; Never allow explicit HARVEST_RETURN (3667) overrides or loop-0 worker splits
        [(harvest-return-ability? ab-id) acc]
        [(and (= frame 0) (or (harvest-gather-ability? ab-id) unit-smart-cmd?)) acc]
        ;; Never allow queued Move -> Build (push-probe-with-building) or Move -> Gather/Smart
        [(and (intent-cmd-queue? it)
              (or (harvest-gather-ability? ab-id) (build-placement-ability? ab-id) unit-smart-cmd?)
              (ormap (lambda (t) (set-member? move-tags-this-step t))
                     (intent-cmd-unit-tags it)))
         acc]
        ;; Last-mile FP-4a wire gate on HARVEST_GATHER (166, 295, 298, 1183, 3666) & resource SMART (1)
        [(and (or (harvest-gather-ability? ab-id) resource-smart-cmd?)
              (fp4a-gather-target-illegal? (exact->inexact (intent-cmd-target-x it))
                                           (exact->inexact (intent-cmd-target-y it))
                                           fp4a-in-place-th-pts
                                           fp4a-hazard-pts))
         acc]
        ;; Enforce 32-loop post-move / post-build gather & unit-SMART guard per worker tag (0 decel skips!)
        ;; plus <= 336f opening mineral anti-bounce lock (0 opening-bounce-overrides!)
        [(or (harvest-gather-ability? ab-id) unit-smart-cmd?)
         (define opening-patch-ht (hash-ref! SB-FP3-OPENING-PATCH-HT sb make-hasheqv))
         (define it-ttag (intent-cmd-target-unit-tag it))
         (define lock-opening-mineral?
           (and (<= frame FP3-OPENING-PATCH-LOCK-LOOPS)
                (or (harvest-gather-ability? ab-id) resource-smart-cmd?)
                (eq? (intent-cmd-target-kind it) 'unit)
                (mineral-patch-target-in-fp? fp it-ttag)))
         (define safe-wtags
           (for/list ([t (in-list (intent-cmd-unit-tags it))]
                      #:when (and (not (set-member? move-tags-this-step t))
                                  (>= (- frame (hash-ref worker-mb-ht t -1000))
                                      FAIRPLAY-DECEL-GUARD-LOOPS)
                                  (or (not lock-opening-mineral?)
                                      (let ([prev-ptag (hash-ref opening-patch-ht t #f)])
                                        (or (not prev-ptag) (= prev-ptag it-ttag))))))
             t))
         (cond
           [(null? safe-wtags) acc]
           [else
            (when (or (harvest-gather-ability? ab-id) resource-smart-cmd?)
              (for ([t (in-list safe-wtags)])
                (set-add! gather-tags-this-step t)))
            (cons (struct-copy intent-cmd it [unit-tags safe-wtags]) acc)])]
        [else (cons it acc)])))

  ;; 2. Coalesce into squad/box batches (including Archon 1766 exact 2-tag pairs)
  ;;    & enforce post-coalesce FP-4b across all attack abilities (23, 24, 25, 3674 & enemy SMART=1):
  ;;    trim workers with (- frame last-g) <= 20 in any >= 3-worker attack batch to at most 2 (2 < 3)!
  (define move-by-tag (make-hasheqv))
  (define-values (raw-batches training-batches)
    (coalesce-intents-into-batches sb (reverse legal-intents) frame live-combat-cnt fp move-by-tag))
  (define batches
    (for/fold ([acc '()]) ([prio+cmd (in-list raw-batches)])
      (define cmd (cdr prio+cmd))
      (define ab-id (fairplay-unit-cmd-ability-id cmd))
      (define tags (fairplay-unit-cmd-unit-tags cmd))
      (define is-atk-cmd?
        (or (memv ab-id '(23 24 25 3674)) ; physics: SC2 ATTACK ability IDs
            (and (= ab-id 1) ; physics: AbilityId.SMART = 1 on enemy unit executes attack
                 (eq? (fairplay-unit-cmd-target-kind cmd) 'unit)
                 (enemy-unit-smart-target? fp (fairplay-unit-cmd-target-unit-tag cmd)))))
      (cond
        [(and is-atk-cmd? (>= (length tags) 3)) ; physics: >= 3-unit attack batch FP-4b threshold
         (define-values (recent-g-tags non-recent-tags)
           (partition (lambda (t)
                        (or (set-member? gather-tags-this-step t)
                            (<= (- frame (hash-ref worker-gather-ht t -1000))
                                FAIRPLAY-DRILL-ATK-GUARD-LOOPS)))
                      tags))
         (if (>= (length recent-g-tags) 3) ; physics: cap recent-gather workers at <= 2 (< 3)
             (let ([trimmed-tags
                    (canonical-sorted-tags
                     (append (take recent-g-tags 2) non-recent-tags))]) ; physics: 2 < 3 makes FP-4b impossible
               (if (null? trimmed-tags)
                   acc
                   (cons (cons (car prio+cmd)
                               (struct-copy fairplay-unit-cmd cmd [unit-tags trimmed-tags]))
                         acc)))
             (cons prio+cmd acc))]
        [else (cons prio+cmd acc)])))
  (set! batches (reverse batches))

  ;; 3. Pre-budget order-diff, 20-loop EPM dedup, & boundary-free Euclidean / border-flyer dedup
  (define sig-ht (selection-batcher-recent-cmd-sigs sb))
  (define unit-pt-ht (selection-batcher-unit-last-pt-cmd-ht sb))
  (define dedup-loops (fairplay-profile-epm-dedup-loops profile))
  (when (> (hash-count sig-ht) MAX-DEDUP-CACHE-ENTRIES)
    (define old-cut (- frame (* 4 dedup-loops))) ; governor-param: prune stale signatures
    (for ([k (in-list (hash-keys sig-ht))])
      (when (< (hash-ref sig-ht k -1000) old-cut)
        (hash-remove! sig-ht k))))
  (when (> (hash-count unit-pt-ht) MAX-DEDUP-CACHE-ENTRIES)
    (define old-pt-cut (- frame (* 4 PINNED-FLYER-MOVE-SUPPRESS-LOOPS))) ; governor-param: prune stale unit pt entries
    (for ([k (in-list (hash-keys unit-pt-ht))])
      (define v (hash-ref unit-pt-ht k #f))
      (when (and (vector? v) (< (vector-ref v 0) old-pt-cut))
        (hash-remove! unit-pt-ht k))))

  (define (nova-ball-batch? tags)
    (and (pair? tags)
         (for/and ([t (in-list tags)])
           (eq? (hash-ref tag->group-ht t 'default) 'nova-ball))))

  (define (active-single-transport-pt? tags)
    (define rec (single-transport-record fp tags))
    (and rec
         (let ([u (rec-unit-hash rec)])
           (or (<= live-combat-cnt 10) ; pro-data: <=10-unit skirmish Warp Prism juggle / cliff-elevator micro
               (> (let ([c (and (hash? u) (hash-ref u 'cargo-space-taken 0))])
                    (if (real? c) c 0))
                  0) ; physics: loaded transport actively ferrying cargo
               (pair? (and (hash? u) (hash-ref u 'passengers #f)))))))

  (define (active-combat-pt-batch? tags ab-id tk q? nova-pt?)
    (and (eq? tk 'point)
         (not q?)
         (not nova-pt?)
         (not (build-placement-ability? ab-id))
         (combat-move-or-attack-ability? ab-id)
         (pair? tags)
         (or (>= (length tags) 2) ; pro-data: >=2-unit combat squad (1u scouts/escorts use 3.5t dedup)
             (active-single-transport-pt? tags))
         (not (ormap (lambda (t) (worker-tag-in-fp? fp t)) tags))
         (not (ormap (lambda (t) (flyer-scout-tag-in-fp? fp t)) tags))
         (not (ormap (lambda (t)
                       (memq (hash-ref tag->group-ht t 'default)
                             '(worker-scout recon-scout watchtower-scout)))
                     tags))))

  ;; A packed group cannot stand on one point. After arrival SC2 clears
  ;; individual orders, so the active-order check alone keeps clicking it.
  ;; Only extend dedup for an exact repeat inside the current burst window.
  (define (settled-squad? tags ab-id tx ty prev-f priority)
    (and (positive? priority)
         (frame-perception? fp)
         (hash? (frame-perception-ally-by-tag fp))
         (pair? (cdr tags))
         (memv ab-id '(16 23)) ; physics: Move or attack-move
         (<= 0 (- frame prev-f) FAIRPLAY-LOOPS-PER-5S)
         (for/and ([t (in-list tags)])
           (define prev (hash-ref unit-pt-ht t #f))
           (define u (rec-unit-hash (hash-ref (frame-perception-ally-by-tag fp) t #f)))
           (and prev u (not (set-member? escape-tags t))
                ;; Home defense gets P1 even for a routine rally to an empty base.
                (or (> priority 1) (eq? (hash-ref tag->group-ht t #f) 'home-defense))
                (= (vector-ref prev 0) prev-f)
                (= (vector-ref prev 1) ab-id)
                (= (vector-ref prev 2) tx) (= (vector-ref prev 3) ty)
                (let ([sym (normalize-unit-sym (rec-sym u))])
                  (and (hash-has-key? TRUE-COMBAT-ARMY-SYMS-HT sym)
                       ;; A deployed tank cannot follow the infantry to the point.
                       (or (eq? sym 'siege-tank-sieged)
                           (let-values ([(x y ok?) (rec-xy u)])
                             (and ok? (<= (fairplay-dist2d x y tx ty) FAIRPLAY-MINIMAP-GRID-TILES))))))
                (or (and (zero? (hash-ref u 'order-ability-id 0)) (null? (hash-ref u 'orders '())))
                    (batch-already-executing-in-fp? fp (list t) ab-id 'point tx ty 0
                                                   COMBAT-PT-JITTER-DEDUP-DIST-TILES))))
         ;; Let the player reassert movement or attack in contact.
         (not (fp-grid-nearest (frame-perception-enemy-all-grid fp)
                               tx ty (/ FAIRPLAY-VIEWPORT-WIDTH 2)))))

  (define non-redundant-batches0
    (for/fold ([acc '()]) ([prio+cmd (in-list batches)])
      (define cmd (cdr prio+cmd))
      (define sig (cmd-epm-signature cmd))
      (define prev-f (hash-ref sig-ht sig -1000)) ; pro-data: unseen signature sentinel
      (define ab-id (fairplay-unit-cmd-ability-id cmd))
      (define tk (fairplay-unit-cmd-target-kind cmd))
      (define tx (fairplay-unit-cmd-target-x cmd))
      (define ty (fairplay-unit-cmd-target-y cmd))
      (define tags (fairplay-unit-cmd-unit-tags cmd))
      (define q? (fairplay-unit-cmd-queue? cmd))
      (define nova-pt?
        (and (eq? tk 'point)
             (not (build-placement-ability? ab-id))
             (nova-ball-batch? tags)))
      (define combat-pt?
        (active-combat-pt-batch? tags ab-id tk q? nova-pt?))
      (define eff-sig-dedup-loops
        (if nova-pt? NOVA-BALL-STEER-MIN-GAP-LOOPS dedup-loops))
      (define eff-pt-bucket
        (cond
          [nova-pt? NOVA-BALL-STEER-DEDUP-DIST-TILES]
          [combat-pt? COMBAT-PT-JITTER-DEDUP-DIST-TILES]
          [else FAIRPLAY-EPM-POINT-BUCKET-TILES]))
      (define repeatable-prod?
        (or (<= 1413 ab-id 1419) ; physics: Protoss Warp-In multiple units onto power field
            (= ab-id ARCHON-MORPH-ABILITY-ID)))
      (cond
        [(and (not repeatable-prod?)
            (or (and (not combat-pt?)
                     (< (- frame prev-f) eff-sig-dedup-loops)
                     ;; A kite ends the previous attack even if the next
                     ;; volley selects exactly the same units and target.
                     ;; Still check the actual orders and budget below.
                     (not (and (not q?) (eq? tk 'unit) (= ab-id 23)
                               (for/or ([t (in-list tags)])
                                 (> (hash-ref sig-ht t prev-f) prev-f)))))
                  (and (eq? tk 'point)
                       (not (build-placement-ability? ab-id))
                       (pt-cmd-redundant-by-unit-euclid? sb fp tags ab-id tx ty frame dedup-loops nova-pt?
                                                         q? combat-pt?))
                  (and combat-pt?
                       (settled-squad? tags ab-id tx ty prev-f (car prio+cmd)))
                  (and (not q?)
                       (batch-already-executing-in-fp?
                        fp
                        tags
                        ab-id
                        tk
                        tx
                        ty
                        (fairplay-unit-cmd-target-unit-tag cmd)
                        eff-pt-bucket))))
         (set-selection-batcher-redundant-noop-suppressed!
          sb (add1 (selection-batcher-redundant-noop-suppressed sb)))
         acc]
        [else (cons prio+cmd acc)])))

  ;; 3b. Coalesce same-step small combat Move/Attack batches (<= 8t for 1u; <= 12t for 1..3u when army >= 8)
  ;; A separate support click must neither absorb stragglers nor be
  ;; pulled into the primary order. Both still pay full event costs.
  (define (support-order? c)
    (define ts (fairplay-unit-cmd-unit-tags c))
    (and (pair? ts) (set-member? support-tags (car ts))))
  (define-values (support regular)
    (if (set-empty? support-tags)
        (values '() (reverse non-redundant-batches0))
        (partition (lambda (p) (support-order? (cdr p))) (reverse non-redundant-batches0))))
  ;; Keep ordinary formation moves and dodge wings together. When a
  ;; different control path or an attack absorbs a move, check that the
  ;; new click still makes progress. Price only the resulting selection.
  (define (formation-move? cmd tags)
    (and (memv (fairplay-unit-cmd-ability-id cmd) '(1 16)) ; physics: point Smart and Move
         (pair? tags)
         (let ([first (hash-ref move-by-tag (car tags) #f)])
           (and first
                (for/and ([tag (in-list (cdr tags))])
                  (define it (hash-ref move-by-tag tag #f))
                  (and it (eq? (intent-cmd-source first) (intent-cmd-source it))))))))
  (define (respect-moves entry)
    (define cmd (cdr entry))
    (define tags (fairplay-unit-cmd-unit-tags cmd))
    (cond
      [(or (hash-empty? move-by-tag)
           (fairplay-unit-cmd-queue? cmd)
           (not (eq? (fairplay-unit-cmd-target-kind cmd) 'point))
           (not (combat-move-or-attack-ability? (fairplay-unit-cmd-ability-id cmd)))
           (formation-move? cmd tags))
       entry]
      [else
       (define tx (fairplay-unit-cmd-target-x cmd))
       (define ty (fairplay-unit-cmd-target-y cmd))
       (define (reversed? tag)
         (define it (hash-ref move-by-tag tag #f))
         (and it
              (let ([mx (intent-cmd-target-x it)] [my (intent-cmd-target-y it)])
                (and (> (fairplay-dist2d tx ty mx my) PT-EUCLID-DEDUP-DIST-TILES)
                     (let-values ([(x y found?) (lookup-unit-xy-in-fp fp tag)])
                       (and found?
                            (< (+ (* (- mx x) (- tx x)) (* (- my y) (- ty y))) 0)))))))
       (define kept (remf* reversed? tags))
       (cond [(null? kept) #f]
             [(eq? kept tags) entry]
             [else (cons (car entry) (struct-copy fairplay-unit-cmd cmd [unit-tags kept]))])]))
  (define non-redundant-batches
    (append support
            (filter-map respect-moves
                        (if free? regular
                            (coalesce-same-step-stragglers sb fp regular
                                                          tag->group-ht live-combat-cnt frame)))))

  (define (standalone-straggler-cmd? cmd)
    (define tags (fairplay-unit-cmd-unit-tags cmd))
    (define ab-id (fairplay-unit-cmd-ability-id cmd))
    (and (not free?) (= (length tags) 1)
         (combat-move-or-attack-ability? ab-id)
         (let ([grp (hash-ref tag->group-ht (car tags) 'default)])
           (not (set-member? NON-STRAGGLER-RALLY-GROUPS grp)))
         (single-combat-straggler-tag? sb fp (car tags) live-combat-cnt frame)))

  (define (small-8plus-combat-cmd? cmd)
    (define tags (fairplay-unit-cmd-unit-tags cmd))
    (define ab-id (fairplay-unit-cmd-ability-id cmd))
    (and (not free?) (>= live-combat-cnt AUDIT-COMBAT-ARMY-FLOOR)
         (<= 1 (length tags) 3) ; governor-param: < 4-tag combat batch subject to >= 4.5 running mean guard
         (combat-move-or-attack-ability? ab-id)
         (let ([grp (hash-ref tag->group-ht (car tags) 'default)])
           (not (set-member? NON-STRAGGLER-RALLY-GROUPS grp)))
         (or (and (not (ormap (lambda (t) (non-straggler-tag-in-fp? fp t)) tags))
                  (for/and ([t (in-list tags)])
                    (single-combat-straggler-tag? sb fp t live-combat-cnt frame)))
             (and (not (ormap (lambda (t) (worker-tag-in-fp? fp t)) tags))
                  (>= (count (lambda (t) (single-combat-straggler-tag? sb fp t live-combat-cnt frame)) tags) 2)))))

  ;; 4. Sort >= 4-tag / non-straggler batches ahead of < 4-tag combat batches
  ;;    so large squad batches credit batch/tag denominators first!
  (define cur-sel (and (not free?) (selection-batcher-active-selection-tags sb)))
  (define ordered-batches
    (sort non-redundant-batches
          (lambda (a b)
            (define pa (car a))
            (define pb (car b))
            (define ca (cdr a))
            (define cb (cdr b))
            (define sa? (or (standalone-straggler-cmd? ca) (small-8plus-combat-cmd? ca)))
            (define sb? (or (standalone-straggler-cmd? cb) (small-8plus-combat-cmd? cb)))
            (define qa? (fairplay-unit-cmd-queue? ca))
            (define qb? (fairplay-unit-cmd-queue? cb))
            (cond
              [(not (eq? sa? sb?)) (not sa?)]
              [(not (= pa pb)) (< pa pb)]
              [(not (eq? qa? qb?)) (not qa?)]
              [(not (eq? (equal? (fairplay-unit-cmd-unit-tags ca) cur-sel)
                         (equal? (fairplay-unit-cmd-unit-tags cb) cur-sel)))
               (equal? (fairplay-unit-cmd-unit-tags ca) cur-sel)]
              [else (> (length (fairplay-unit-cmd-unit-tags ca))
                       (length (fairplay-unit-cmd-unit-tags cb)))]))))

  ;; 5. Estimated event costs, FP-8b batch size guard and budget admission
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
  (define strag-wait-ht (selection-batcher-straggler-wait-since-ht sb))

  ;; Below the eight-unit audit threshold, two distinct groups can
  ;; deadlock. Neither three-unit order can earn credit toward an
  ;; eight-unit average. Require disjoint orders for the entire army,
  ;; either a defensive move outside the attacking group's viewport
  ;; or two separate home-defense contacts beyond one half-screen.
  (define split-orders
    (and (< live-combat-cnt AUDIT-CREDIT-ARMY-FLOOR)
         (>= live-combat-cnt AUDIT-COMBAT-ARMY-FLOOR)
         (let ()
           (define (group-order group ability [support? #f])
             (for/first ([p (in-list ordered-batches)]
                         #:do [(define c (cdr p))
                               (define ts (fairplay-unit-cmd-unit-tags c))]
                         #:when (and (= (fairplay-unit-cmd-ability-id c) ability)
                                     (eq? (support-order? c) support?)
                                     (eq? (fairplay-unit-cmd-target-kind c) 'point)
                                     (not (fairplay-unit-cmd-queue? c))
                                     (pair? ts) (pair? (cdr ts))
                                     (for/and ([t (in-list ts)])
                                       (and (eq? (hash-ref tag->group-ht t #f) group)
                                            (single-combat-straggler-tag? sb fp t live-combat-cnt frame)))))
               c))
           (define second-line (and (pair? support) (group-order 'home-defense 23 #t)))
           (define back (or second-line (group-order 'home-defense 16)))
           (define front (group-order (if second-line 'home-defense 'main-army) 23))
           (and back front
                (= live-combat-cnt (set-count (list->seteqv
                                              (append (fairplay-unit-cmd-unit-tags back)
                                                      (fairplay-unit-cmd-unit-tags front)))))
                (> (fairplay-dist2d (fairplay-unit-cmd-target-x back) (fairplay-unit-cmd-target-y back)
                                    (fairplay-unit-cmd-target-x front) (fairplay-unit-cmd-target-y front))
                   (if second-line (/ FAIRPLAY-VIEWPORT-WIDTH 2) FAIRPLAY-VIEWPORT-WIDTH))
                (list back front)))))

  ;; At six or seven fighters no order earns eight-unit batch credit.
  ;; A complete hotkey group can still answer a visible contact even if
  ;; the other squad acted on a different frame. Keep the small-batch
  ;; cooldown and require a target within one minimap cell of the enemy.
  (define (bound-defense-intercept? cmd tags)
    (and (< live-combat-cnt AUDIT-CREDIT-ARMY-FLOOR)
         (pair? (cdr tags))
         (= (fairplay-unit-cmd-ability-id cmd) 23) ; physics: SC2 attack-move
         (eq? (fairplay-unit-cmd-target-kind cmd) 'point)
         (not (fairplay-unit-cmd-queue? cmd))
         (equal? (sort tags <)
                 (vector-ref (selection-batcher-control-groups sb)
                             (squad-cg-slot-ref 'home-defense 3))) ; governor-param: defense hotkey
         (for/and ([t (in-list tags)])
           (and (eq? (hash-ref tag->group-ht t #f) 'home-defense)
                (single-combat-straggler-tag? sb fp t live-combat-cnt frame)))
         (fp-grid-nearest (frame-perception-enemy-all-grid fp)
                          (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)
                          FAIRPLAY-MINIMAP-GRID-TILES #:include-bldgs? #f
                          #:pred (lambda (e)
                                   (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1))))) ; physics: visible

  (define p0-burst-starved? #f)
  (define admitted '())
  (for ([prio+cmd (in-list ordered-batches)])
    (define prio (car prio+cmd))
    (define cmd (cdr prio+cmd))
    (define tags (fairplay-unit-cmd-unit-tags cmd))
    (define ab-id (fairplay-unit-cmd-ability-id cmd))
    (define straggler? (standalone-straggler-cmd? cmd))
    (define small8? (small-8plus-combat-cmd? cmd))
    (define avg8-ok?
      (cond
        [(not small8?) #t]
        [else
         (define tot8 (selection-batcher-emitted-combat-8plus sb))
         (define tags8 (selection-batcher-emitted-combat-tags-8plus sb))
         (define sub4-8 (selection-batcher-emitted-sub4-8plus sb))
         (define siege-focus?
           (and (eq? (fairplay-unit-cmd-target-kind cmd) 'unit)
                (= ab-id 23) ; physics: SC2 ATTACK unit target-fire
                (for/and ([t (in-list tags)])
                  (siege-unit-target-fire-tag-in-fp? fp t))))
         (define req-avg8
           (if siege-focus?
               MIN-AVG-SIEGE-TARGET-BATCH-8PLUS
               MIN-AVG-COMBAT-BATCH-8PLUS))
         (define cur-avg8
           (if (> tot8 0)
               (/ (exact->inexact tags8) (exact->inexact tot8))
               0.0)) ; physics: 0.0 initial average sentinel before first 8+ batch
         (define dyn-sub4-min-gap
           (cond
             [(>= cur-avg8 6.0) 12] ; pro-data: 12f (0.54s) specialist/pullback cadence when running mean >= 6.0
             [(>= cur-avg8 4.8) SUB4-8PLUS-MIN-GAP-LOOPS] ; governor-param: 24f (1.07s) cadence when running mean 4.8..6.0
             [else 48])) ; governor-param: 48f (2.14s) protective gap when running mean approaches 4.6 floor
         (or (and split-orders (memq cmd split-orders))
             (and (>= (- frame (selection-batcher-last-sub4-8plus-frame sb)) dyn-sub4-min-gap)
                  (bound-defense-intercept? cmd tags))
             (and siege-focus?
                  (< live-combat-cnt AUDIT-CREDIT-ARMY-FLOOR)
                  (>= (length tags) 2)) ; physics: 2..3 Sieged Tank/Lib splash-safety redirects when live-combat < 8
             (and (> tot8 0) ; governor-param: require >= 4-tag combat batch first when army >= 8
                  (>= (/ (+ (exact->inexact tags8) (exact->inexact (length tags)))
                         (+ (exact->inexact tot8) 1.0))
                      req-avg8)
                  (or siege-focus?
                      (and (= prio 0) ; governor-param: P0 emergency AoE dodge (>=2 tags) bypasses sub-4 gap while preserving avg>=4.6
                           (= ab-id 16) ; physics: SC2 MOVE
                           (>= (length tags) 2)) ; pro-data: >=2-unit cohort never inflates single_unit_combat_pct
                      (and (<= (/ (+ (exact->inexact sub4-8) 1.0)
                                  (+ (exact->inexact tot8) 1.0))
                               (+ MAX-SUB4-COMBAT-FRAC-8PLUS 1e-9))
                           (>= (- frame (selection-batcher-last-sub4-8plus-frame sb))
                               dyn-sub4-min-gap)))))]))
    (define straggler-admissible?
      (and avg8-ok?
           (cond
             [(not straggler?) #t]
             [else
              (define u-tag (car tags))
              (define since (hash-ref! strag-wait-ht u-tag (lambda () frame)))
              (define waited (max 0 (- frame since)))
              (define tot4 (selection-batcher-emitted-combat-batches sb))
              (define one4 (selection-batcher-emitted-1u-combat-batches sb))
              (define ratio4-ok?
                (<= (/ (+ (exact->inexact one4) 1.0) (+ (exact->inexact tot4) 1.0))
                    (+ FAIRPLAY-STRAGGLER-MAX-FRAC 1e-9)))
              (define ratio8-ok?
                (or (< live-combat-cnt AUDIT-COMBAT-ARMY-FLOOR)
                    (let ([tot8 (selection-batcher-emitted-combat-8plus sb)]
                          [one8 (selection-batcher-emitted-1u-8plus sb)])
                      (<= (/ (+ (exact->inexact one8) 1.0) (+ (exact->inexact tot8) 1.0))
                          (+ FAIRPLAY-STRAGGLER-MAX-FRAC 1e-9)))))
              (and (>= waited FAIRPLAY-STRAGGLER-DEFER-LOOPS)
                   (>= (- frame (selection-batcher-last-1u-straggler-frame sb)) STRAGGLER-MIN-GAP-LOOPS)
                   ratio4-ok?
                   ratio8-ok?)])))

    (when straggler-admissible?
      ;; Raw unit commands need no selection, hotkey recall or subgroup tab.
      (define same-sel? (or free? (equal? tags (selection-batcher-active-selection-tags sb))))
      (define ordinary-cost
        (cond [same-sel? 1]
              [(and in-view? (frame-perception? fp))
               (unless selection-cost
                 (set! selection-cost (make-remote-selection-cost sb fp in-view?)))
               (add1 (selection-cost tags))]
              [else 2]))
      (define-values (selected focus apm-cost)
        (if (and (not same-sel?) in-view? (frame-perception? fp))
            (subgroup-selection sb fp cmd training-batches ordinary-cost)
            (values tags #f ordinary-cost)))
      (define epm-cost 1)
      (define burst-ok? (<= (+ apm-5s apm-cost) max-5s-events))
      (define is-gather-wire-cmd?
        (or (harvest-gather-ability? ab-id)
            (and (= ab-id 1) ; physics: AbilityId.SMART = 1 on mineral/gas resource audits as worker-gather
                 (eq? (fairplay-unit-cmd-target-kind cmd) 'unit)
                 (resource-unit-smart-target? fp (fairplay-unit-cmd-target-unit-tag cmd)))))
      (define fp3-early5s-ok?
        (or (not is-gather-wire-cmd?)
            (> frame FAIRPLAY-LOOPS-PER-5S)
            (< (hash-ref SB-FP3-EARLY-GATHER-COUNT-HT sb 0) FP3-MAX-EARLY-5S-GATHER-CMDS)))
      (cond
        [(and (not (and (> prio 0) p0-burst-starved?))
              fp3-early5s-ok?
              (<= (+ apm-60s apm-cost) (+ apm-cap 1e-9))
              burst-ok?
              (<= (+ epm-60s epm-cost) (+ epm-cap 1e-9)))
         (set! apm-60s (+ apm-60s apm-cost))
         (set! apm-5s (+ apm-5s apm-cost))
         (set! epm-60s (+ epm-60s epm-cost))
         (set-selection-batcher-active-selection-tags! sb selected)
         (set-selection-batcher-focused-type! sb focus)
         (set-selection-batcher-apm-event-log!
          sb (cons (cons frame apm-cost) (selection-batcher-apm-event-log sb)))
         (set-selection-batcher-epm-event-log!
          sb (cons frame (selection-batcher-epm-event-log sb)))
         (hash-set! sig-ht (cmd-epm-signature cmd) frame)
         ;; Record only committed movement. Queued waypoints leave the
         ;; current order intact and rejected moves never reach this point.
         (when (and (not (fairplay-unit-cmd-queue? cmd))
                    (eq? (fairplay-unit-cmd-target-kind cmd) 'point)
                    (= (canonicalize-pt-dedup-ability ab-id) 16))
           (for ([t (in-list tags)]) (hash-set! sig-ht t frame)))
         (when (and (eq? (fairplay-unit-cmd-target-kind cmd) 'point)
                    (not (build-placement-ability? ab-id)))
           (define canon-ab (canonicalize-pt-dedup-ability ab-id))
           (define ctx (fairplay-unit-cmd-target-x cmd))
           (define cty (fairplay-unit-cmd-target-y cmd))
           (for ([t (in-list tags)])
             (define-values (ux uy uok?) (lookup-unit-xy-in-fp fp t))
             (hash-set! unit-pt-ht t (vector frame canon-ab ctx cty ux uy uok?))))
         ;; Record worker move/hold/smart timestamps for FP-2 decel-skip guard (BUILD_* exempt)
         (when (or (= ab-id 1) ; physics: AbilityId.SMART = 1
                   (move-or-hold-ability? ab-id))
           (for ([t (in-list tags)])
             (hash-set! worker-mb-ht t frame)))
         (when is-gather-wire-cmd?
           (when (and (>= frame 1) (<= frame FAIRPLAY-LOOPS-PER-5S)) ; physics: 1..112f opening 5.0s FP-3 window
             (hash-update! SB-FP3-EARLY-GATHER-COUNT-HT sb add1 0))
           (when (and (<= frame FP3-OPENING-PATCH-LOCK-LOOPS)
                      (eq? (fairplay-unit-cmd-target-kind cmd) 'unit))
             (define w-ttag (fairplay-unit-cmd-target-unit-tag cmd))
             (when (mineral-patch-target-in-fp? fp w-ttag)
               (define opening-patch-ht (hash-ref! SB-FP3-OPENING-PATCH-HT sb make-hasheqv))
               (for ([t (in-list tags)])
                 (hash-set! opening-patch-ht t w-ttag))))
           (for ([t (in-list tags)])
             (hash-set! worker-gather-ht t frame)))
         ;; Clear straggler wait timestamps for all admitted tags & update combat batch ratio counters
         (for ([t (in-list tags)])
           (hash-remove! strag-wait-ht t))
         (when straggler?
           (set-selection-batcher-last-1u-straggler-frame! sb frame))
         (when (and (>= live-combat-cnt MIN-ARMY-FOR-STRAGGLER-GUARD)
                    (combat-move-or-attack-ability? ab-id)
                    (let ([grp (if (pair? tags) (hash-ref tag->group-ht (car tags) 'default) 'default)])
                      (not (set-member? NON-STRAGGLER-RALLY-GROUPS grp)))
                    (or (not (ormap (lambda (t) (non-straggler-tag-in-fp? fp t)) tags))
                        (and (not (ormap (lambda (t) (worker-tag-in-fp? fp t)) tags))
                             (>= (count (lambda (t) (not (non-straggler-tag-in-fp? fp t))) tags) 2)))) ; governor-param: credit mixed army+caster CG when >=2 pure-combat tags
           (set-selection-batcher-emitted-combat-batches!
            sb (add1 (selection-batcher-emitted-combat-batches sb)))
           (when (= (length tags) 1)
             (set-selection-batcher-emitted-1u-combat-batches!
              sb (add1 (selection-batcher-emitted-1u-combat-batches sb))))
           (when (>= live-combat-cnt AUDIT-CREDIT-ARMY-FLOOR)
             (set-selection-batcher-emitted-combat-8plus!
              sb (add1 (selection-batcher-emitted-combat-8plus sb)))
             (set-selection-batcher-emitted-combat-tags-8plus!
              sb (+ (selection-batcher-emitted-combat-tags-8plus sb) (length tags))))
           (when (>= live-combat-cnt AUDIT-COMBAT-ARMY-FLOOR)
             (when (< (length tags) 4) ; governor-param: track < 4-tag 6+ combat batches conservatively
               (set-selection-batcher-emitted-sub4-8plus!
                sb (add1 (selection-batcher-emitted-sub4-8plus sb)))
               (set-selection-batcher-last-sub4-8plus-frame! sb frame))
             (when (= (length tags) 1)
               (set-selection-batcher-emitted-1u-8plus!
                sb (add1 (selection-batcher-emitted-1u-8plus sb))))))
         (set-selection-batcher-total-emitted-cmds!
          sb (add1 (selection-batcher-total-emitted-cmds sb)))
         (set-selection-batcher-total-replay-apm-events!
          sb (+ (selection-batcher-total-replay-apm-events sb) apm-cost))
         (set-selection-batcher-total-estimated-epm-events!
          sb (+ (selection-batcher-total-estimated-epm-events sb) epm-cost))
         (set! admitted (cons cmd admitted))]
        [else
         (when (and (= prio 0) (not burst-ok?))
           (set! p0-burst-starved? #t))
         (set-selection-batcher-budget-deferred-count!
          sb (add1 (selection-batcher-budget-deferred-count sb)))])))

  (when (and (not free?) (pair? admitted) in-view?)
    (define extra
      (save-visible-wing! sb in-view? (min (- apm-cap apm-60s) (- max-5s-events apm-5s))
                          live-combat-cnt fp admitted))
    (when extra
      (set! apm-60s (+ apm-60s extra))
      (set-selection-batcher-apm-event-log!
       sb (cons (cons frame extra) (selection-batcher-apm-event-log sb)))
      (set-selection-batcher-total-replay-apm-events!
       sb (+ extra (selection-batcher-total-replay-apm-events sb)))))
  (when (> apm-60s (selection-batcher-rolling-60s-apm-peak sb))
    (set-selection-batcher-rolling-60s-apm-peak! sb apm-60s))
  (when (> epm-60s (selection-batcher-rolling-60s-epm-peak sb))
    (set-selection-batcher-rolling-60s-epm-peak! sb epm-60s))

  (reverse admitted))
