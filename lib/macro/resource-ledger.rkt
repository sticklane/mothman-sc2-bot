#lang racket/base

;; =============================================================================
;; Layer 2 Orthogonal Resource & Facility-Slot Ledger (`lib/macro/resource-ledger.rkt`)
;;
;; Single-authority resource, supply, larva, and producer-slot ledger:
;;   1. Disjoint producer queues (`'worker`, `'townhall-bare` vs `'townhall-any`,
;;      `'larva`, Terran TechLab/Reactor/Naked slots, Gateways/WarpGates, morph pools).
;;   2. Time-horizon Forward Feasibility Slack (`eta_after <= eta_before`) with
;;      2.0s anti-Zeno lock and Slot Duration Non-Interference (`d_B <= tau_j`).
;;   3. Gas stoichiometry (`target-gas-workers` G*) computed strictly from active
;;      facility drain, reservations, and completing tech, completely decoupled
;;      from policy `worker-target` caps.
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         "../neural/goal-cortex.rkt"
         "macro-types.rkt"
         "corruptor-demand.rkt"
         "tech-dag.rkt")

(provide (except-out (struct-out resource-ledger)
                     set-resource-ledger-avail-min!
                     set-resource-ledger-avail-gas!
                     set-resource-ledger-avail-supply!
                     set-resource-ledger-committed-orders!
                     set-resource-ledger-reservations!)
         MACRO-MINERAL-RATE-PER-WORKER-SEC
         MACRO-GAS-RATE-PER-WORKER-SEC
         MACRO-MULE-MINERAL-RATE-SEC
         MACRO-ANTI-ZENO-LOCK-SEC
         MACRO-FLOW-HORIZON-SEC
         MACRO-GAS-STAFFING-BANK
         active-geyser-counts-for-input
         mining-geyser-counts
         compute-live-income-rates
         refusal-active?
         make-resource-ledger
         ledger-open-slot-count
         slot-has-active-reservation?
         resolve-producer-slot-for-node
         ledger-ready-except-minerals?
         ledger-can-commit-without-delay?
         ledger-max-committable-count
         ledger-try-commit!
         ledger-retain-orders!
         ledger-prune!
         ledger-protect-opening-building!
         rebuild-ledger-reservations!
         ledger-reserve!
         ledger-committed-requests
         ledger-committed-unit-count
         effective-worker-count-with-th-orders
         recompute-reservations-etas
         set-ledger-crisis-preempt?!
         ledger-crisis-preempt?
         set-ledger-neural-directive!
         ledger-neural-directive
         reset-ledger-stoichiometry-hysteresis!
         compute-flow-stoichiometry)

(define MACRO-MINERAL-RATE-PER-WORKER-SEC (/ 58.0 60.0)) ; physics: 58 M/min standard LotV close/far average
(define MACRO-OVERSAT-MINERAL-FACTOR      0.35)          ; physics: 3rd worker per patch yields ~35% marginal M/sec
(define MACRO-GAS-RATE-PER-WORKER-SEC     (/ 54.0 60.0)) ; physics: 54 G/min per standard Vespene worker
(define MACRO-RICH-GAS-MULTIPLIER         2.0)           ; physics: Rich Vespene geyser yields 2x gas per trip
(define MACRO-MULE-MINERAL-RATE-SEC       (/ 210.0 60.0)); physics: 210 M/min per active Orbital MULE
(define MACRO-ANTI-ZENO-LOCK-SEC          2.0)           ; governor-param: 2.0s single-trip harvest variance lock
(define MACRO-SURVIVAL-RESERVE-HORIZON    60.0)          ; governor-param: max 60s escrow horizon for T0 survival
(define MACRO-BO-EXPAND-RESERVE-HORIZON   32.0)          ; governor-param: opening BO natural/3rd save horizon matches T1-core
(define MACRO-EXPAND-RESERVE-HORIZON      12.0)          ; governor-param: <= 12s paced midgame expansion save window
(define MACRO-CORE-RESERVE-HORIZON        32.0)          ; governor-param: max 32s escrow horizon for T1/T2 items
(define MACRO-BUSY-SLOT-RESERVE-MAX-SEC   12.0)          ; governor-param: max busy-slot wait eligible for reservation
(define MACRO-FLOW-HORIZON-SEC            30.0)          ; governor-param: 30s steady-state stoichiometry window
(define MACRO-FWD-TECH-WINDOW-SEC         25.0)          ; physics: 25s lead window to pre-fill gas before tech finishes
(define MACRO-COMPLETING-FAC-WEIGHT       0.65)          ; governor-param: 0.65x drain weight on completing facilities
(define MACRO-GAS-STAFFING-BANK          200)            ; governor-param: protect the runtime full-geyser floor below 200G
(define MACRO-GAS-TAPER-FLOOR             550.0)         ; physics: >= 550G above reserved gas begins smooth surplus taper
(define MACRO-GAS-TAPER-SPAN              350.0)         ; governor-param: 550..900G smooth gas-bank taper span
(define MACRO-MIN-BACKBONE-FLOOR          12)            ; physics: >= 12 workers minimum 1-base mineral backbone
(define MACRO-MIN-BACKBONE-PER-BASE       6)             ; physics: 6 mineral workers/base floor preserves gas slots after harass
(define MACRO-GSTAR-HOLD-FRAMES           67)            ; governor-param: 3.0s (67f @ 22.4fps) G* hysteresis hold

;; Per-ledger crisis preemption flag, neural goal-directive context, & per-engine-state G* hysteresis table
(define *ledger-crisis-preempt-table* (make-weak-hasheq))
(define *ledger-neural-directive-table* (make-weak-hasheq))
(define *ledger-at-max-supply-cap-table* (make-weak-hasheq))
(define *ledger-step-input-table* (make-weak-hasheq))
(define *stoich-hysteresis-table* (make-weak-hasheq))
(define *stale-short-slot-wait-table* (make-weak-hasheq))
(define *ledger-stale-slots-table* (make-weak-hasheq))

(define (set-ledger-crisis-preempt?! ledger flag?)
  (when (resource-ledger? ledger)
    (hash-set! *ledger-crisis-preempt-table* ledger (and flag? #t))))

(define (ledger-crisis-preempt? ledger)
  (and (resource-ledger? ledger)
       (hash-ref *ledger-crisis-preempt-table* ledger #f)))

(define (set-ledger-neural-directive! ledger dir)
  (when (resource-ledger? ledger)
    (if (goal-directive? dir)
        (hash-set! *ledger-neural-directive-table* ledger dir)
        (hash-remove! *ledger-neural-directive-table* ledger))))

(define (ledger-neural-directive ledger)
  (and (resource-ledger? ledger)
       (hash-ref *ledger-neural-directive-table* ledger #f)))

(define (reset-ledger-stoichiometry-hysteresis! key)
  (when key
    (hash-remove! *stoich-hysteresis-table* key)
    (hash-remove! *stale-short-slot-wait-table* key)))

(struct resource-ledger
  (frame                ;; Exact-Nonnegative-Integer
   race                 ;; 'Zerg | 'Terran | 'Protoss
   avail-min            ;; Exact-Nonnegative-Integer
   avail-gas            ;; Exact-Nonnegative-Integer
   avail-supply         ;; Exact-Integer
   m-rate-sec           ;; Flonum
   g-rate-sec           ;; Flonum
   open-slots           ;; Mutable-HashTable: Symbol -> Exact-Nonnegative-Integer
   slot-next-free-sec   ;; Immutable-HashTable: Symbol -> Flonum
   physical-refusals    ;; Any
   committed-orders     ;; (Listof ledger-request) in reverse commit order
   reservations)        ;; (Listof ledger-reservation) in hierarchical order
  #:mutable #:transparent)

(define (ht-int ht k [default 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k default)])
        (if (real? v) (max 0 (inexact->exact (floor v))) default))
      default))

(define (ht-fl ht k [default 0.0])
  (if (hash? ht)
      (let ([v (hash-ref ht k default)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (max 0.0 (exact->inexact v))
            default))
      default))

(define (clamp-fl v lo hi)
  (max lo (min hi (exact->inexact v))))

(define (ledger-committed-unit-count ledger sym)
  (for/sum ([r (in-list (ledger-committed-requests ledger))]
            #:when (eq? (ledger-request-id r) sym))
    (ledger-request-count r)))

;; Worker population includes idle workers and orders already in production.
;; The runtime's unit counts already include orders, so take the larger count.
(define (th-order-is-worker? ord)
  (cond
    [(exact-integer? ord) (and (memv ord '(524 1006 1342)) #t)] ; sc2-constant: TrainSCV(524), TrainProbe(1006), TrainDrone(1342)
    [(symbol? ord)
     (and (memq ord '(scv probe drone train-scv train-probe nexustrain-probe commandcentertrain-scv larvatrain-drone)) #t)]
    [(hash? ord)
     (or (th-order-is-worker? (hash-ref ord 'ability-id #f))
         (th-order-is-worker? (hash-ref ord 'ability #f))
         (th-order-is-worker? (hash-ref ord 'unit #f))
         (th-order-is-worker? (hash-ref ord 'type #f)))]
    [else #f]))

(define (count-th-in-progress-worker-orders input fp w-sym)
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define explicit-pend
    (if (hash? anchors-ht)
        (max (ht-int anchors-ht 'pending-workers 0)
             (ht-int anchors-ht 'in-progress-workers 0))
        0))
  (define fp-th-orders
    (if (frame-perception? fp)
        (+ (fp-ally-in-prog-count fp w-sym)
           (for/sum ([th (in-list (frame-perception-ally-ths fp))]
                     #:when (hash? th))
             (define ords (hash-ref th 'orders #f))
             (cond
               [(and (list? ords) (pair? ords))
                (count th-order-is-worker? ords)]
               [(or (th-order-is-worker? (hash-ref th 'order-ability-id #f))
                    (th-order-is-worker? (hash-ref th 'order #f))
                    (eq? (hash-ref th 'training-probe? #f) #t)
                    (eq? (hash-ref th 'training-scv? #f) #t)
                    (eq? (hash-ref th 'training-worker? #f) #t))
                1]
               [else 0])))
        0))
  (max explicit-pend fp-th-orders))

(define (effective-worker-count-with-th-orders input)
  (define race (macro-step-input-race input))
  (define fp (macro-step-input-perception input))
  (define w-sym (race-worker-sym race))
  (define harv-w (+ (max 0 (macro-step-input-mineral-harvesters input))
                    (max 0 (macro-step-input-gas-harvesters input))))
  (define uc-w (count-equivalent-units (macro-step-input-unit-counts input) w-sym))
  (define in-prog-th-w (count-th-in-progress-worker-orders input fp w-sym))
  (if (and (frame-perception? fp) (> (fp-ally-count fp w-sym) 0))
      (max (+ (max harv-w (fp-ally-count fp w-sym)) in-prog-th-w) uc-w)
      (+ (max harv-w uc-w) in-prog-th-w)))

;; Computes `(values m-rate-sec g-rate-sec)` from live harvesters, bases, MULEs, and rich geysers.
(define (compute-live-income-rates mineral-harvesters
                                   gas-harvesters
                                   #:ready-bases [ready-bases 1]
                                   #:active-mules [active-mules 0]
                                   #:ready-geysers [ready-geysers 0]
                                   #:rich-geysers [rich-geysers 0])
  (define mw (max 0 mineral-harvesters))
  (define gw (max 0 gas-harvesters))
  (define rb (max 1 ready-bases))
  (define ideal-m (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE rb)) ; physics: 16 ideal mineral slots/base
  (define max-m (* 24 rb)) ; physics: 24 physical 3-per-patch ceiling/base
  (define base-mw (min mw ideal-m))
  (define over-mw (max 0 (- (min mw max-m) ideal-m)))
  (define m-rate
    (+ (* (exact->inexact base-mw) MACRO-MINERAL-RATE-PER-WORKER-SEC)
       (* (exact->inexact over-mw) MACRO-MINERAL-RATE-PER-WORKER-SEC MACRO-OVERSAT-MINERAL-FACTOR)
       (* (exact->inexact (max 0 active-mules)) MACRO-MULE-MINERAL-RATE-SEC)))
  (define rg (max 0 (min rich-geysers (max ready-geysers rich-geysers))))
  (define tot-g (max 1 ready-geysers rg))
  (define rich-mult
    (if (> rg 0)
        (/ (+ (exact->inexact (- tot-g rg))
              (* MACRO-RICH-GAS-MULTIPLIER (exact->inexact rg)))
           (exact->inexact tot-g))
        1.0))
  (define g-rate
    (* (exact->inexact gw) MACRO-GAS-RATE-PER-WORKER-SEC rich-mult))
  (values m-rate g-rate))

;; Pure check whether `id` is temporarily blocked by a wire/placement refusal.
;; Supports hash (`sym -> expire-frame | boolean`), alist, list, or set.
(define (refusal-active? refusals id frame)
  (cond
    [(not refusals) #f]
    [(hash? refusals)
     (define v (hash-ref refusals id #f))
     (cond
       [(not v) #f]
       [(eq? v #t) #t]
       [(real? v) (> v frame)]
       [else #f])]
    [(list? refusals)
     (let loop ([xs refusals])
       (cond
         [(null? xs) #f]
         [(eq? (car xs) id) #t]
         [(and (pair? (car xs)) (eq? (caar xs) id))
          (define exp-f (cdar xs))
          (if (real? exp-f) (> exp-f frame) (and exp-f #t))]
         [else (loop (cdr xs))]))]
    [else #f]))

(define (ready-bases-for-race race ready-bldgs)
  (case race
    [(Zerg)    (count-equivalent-structures ready-bldgs 'hatchery)]
    [(Protoss) (count-equivalent-structures ready-bldgs 'nexus)]
    [else      (count-equivalent-structures ready-bldgs 'command-center)]))

(define (ready-geysers-for-race race ready-bldgs)
  (case race
    [(Zerg)    (+ (ht-int ready-bldgs 'extractor) (ht-int ready-bldgs 'extractor-rich))]
    [(Protoss) (+ (ht-int ready-bldgs 'assimilator) (ht-int ready-bldgs 'assimilator-rich))]
    [else      (+ (ht-int ready-bldgs 'refinery) (ht-int ready-bldgs 'refinery-rich))]))

;; Returns `(values active-ready in-prog occupied-vents)`:
;;   - `active-ready`: completed geyser structures with harvestable Vespene (`vespene-contents > 0`,
;;     or synthetic test fixtures with `vespene-contents = 0` and `ideal-harvesters > 0`);
;;   - `in-prog`: geyser structures currently under construction;
;;   - `occupied-vents`: total geyser vents already occupied (including depleted early geysers).
;; Falls back to `ready-bldg-counts` / `total-bldg-counts` when `frame-perception` omits `ally-gas-bldgs`.
(define (active-geyser-counts-for-input input)
  (define-values (ready pending occupied _rich) (mining-geyser-counts input))
  (values ready pending occupied))

;; A surviving refinery occupies its vent even if its dropoff was lost.
;; Count routine jobs only, leaving emergency transfers to saturation policy.
(define (mining-geyser-counts input [rich-hint 0])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define raw-rdy (ready-geysers-for-race race rdy))
  (define raw-tot (max raw-rdy (ready-geysers-for-race race tot)))
  (define fp (macro-step-input-perception input))
  (define gas-bldgs (and (frame-perception? fp) (frame-perception-ally-gas-bldgs fp)))
  (define halls (and (frame-perception? fp) (frame-perception-ally-completed-ths fp)))
  (define (located? b)
    (and (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
  (define complete?
    (and halls (>= (length halls) (ready-bases-for-race race rdy)) (andmap located? halls)))
  (define (accessible? b)
    (or (not complete?) (not (located? b))
        (fp-grid-ormap-within (frame-perception-ally-all-grid fp)
                              (exact->inexact (hash-ref b 'x)) (exact->inexact (hash-ref b 'y))
                              SC2-BASE-RESOURCE-RADIUS
                              (lambda (e _d2) (fp-entry-ready-dropoff? e)))))
  (define fallback-rich
    (min raw-rdy (max rich-hint (+ (ht-int rdy 'extractor-rich)
                                   (ht-int rdy 'assimilator-rich)
                                   (ht-int rdy 'refinery-rich)))))
  (if (pair? gas-bldgs)
      (let ()
        (define any-live-vespene?
          (ormap (lambda (b)
                   (and (hash? b)
                        (let ([vr (or (hash-ref b 'vespene-contents #f)
                                      (hash-ref b 'gas-contents #f)
                                      (hash-ref b 'vespene #f))])
                          (and (real? vr) (> (exact->inexact vr) 0.5))))) ; physics: > 0.5G marks explicit live reserve
                 gas-bldgs))
        (let-values ([(act-rdy in-p tot-v rich)
                      (for/fold ([ar 0] [ip 0] [tv 0] [rg 0]) ([b (in-list gas-bldgs)] #:when (hash? b))
                        (define bp-raw (or (hash-ref b 'build-progress #f) (hash-ref b 'build_progress 1.0)))
                        (define bp (if (real? bp-raw) (exact->inexact bp-raw) 1.0))
                        (define done?
                          (and (>= bp SC2-BUILD-COMPLETE-PROGRESS)
                               (not (eq? (hash-ref b 'under-construction #f) #t))
                               (not (eq? (hash-ref b 'is-completed #t) #f))))
                        (define v-raw
                          (or (hash-ref b 'vespene-contents #f)
                              (hash-ref b 'gas-contents #f)
                              (hash-ref b 'vespene #f)))
                        (define ih-raw
                          (or (hash-ref b 'ideal-harvesters #f)
                              (hash-ref b 'ideal_harvesters #f)))
                        (define vesp (if (real? v-raw) (exact->inexact v-raw) 1500.0)) ; physics: 1500G default live geyser contents
                        (define non-depleted?
                          (or (> vesp 0.5) ; physics: > 0.5G marks non-depleted geyser
                              (and (not any-live-vespene?)
                                   (real? ih-raw)
                                   (> ih-raw 0)))) ; physics: SC2 raw.proto sets ideal_harvesters=0 on depletion
                        (define active? (and done? non-depleted? (accessible? b)))
                        (values (if active? (add1 ar) ar)
                                (if done? ip (add1 ip))
                                (add1 tv)
                                (if (and active? (fp-rich-geyser? b)) (add1 rg) rg)))])
          (values act-rdy
                  (max in-p (max 0 (- raw-tot raw-rdy)))
                  (max tot-v raw-tot)
                  (if complete? rich (min act-rdy (max rich fallback-rich))))))
      (values raw-rdy (max 0 (- raw-tot raw-rdy)) raw-tot fallback-rich)))

;; Populates canonical disjoint producer slots from `macro-step-input`.
(define (build-disjoint-open-slots input)
  (define slots (make-hasheq))
  (define raw-open (macro-step-input-open-slots input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define race (macro-step-input-race input))
  (when (hash? raw-open)
    (for ([(k v) (in-hash raw-open)])
      (when (and (symbol? k) (real? v))
        (hash-set! slots k (max 0 (inexact->exact (floor v)))))))

  (define (ensure-slot! k fallback)
    (unless (hash-has-key? slots k)
      (hash-set! slots k (max 0 fallback))))

  (define workers-avail
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))
  (ensure-slot! 'worker (max 0 workers-avail))
  (ensure-slot! 'larva (max 0 (macro-step-input-larva-count input)))

  ;; TownHall queues: separate bare morphable TownHalls from general worker/queen queues
  (define rdy-ths (ready-bases-for-race race rdy))
  (define raw-th-open
    (if (hash? raw-open)
        (hash-ref raw-open 'townhall-any
                  (hash-ref raw-open 'townhall rdy-ths))
        rdy-ths))
  (hash-set! slots 'townhall-any (max 0 raw-th-open))
  (hash-set! slots 'townhall (max 0 raw-th-open))

  (case race
    [(Terran)
     ;; A bare CC with an in-progress OC/PF morph shows `total > ready` on OC/PF
     (define morphing-ths
       (+ (max 0 (- (ht-int tot 'orbital-command) (ht-int rdy 'orbital-command)))
          (max 0 (- (ht-int tot 'planetary-fortress) (ht-int rdy 'planetary-fortress)))))
     (define bare-cc (max 0 (- (ht-int rdy 'command-center) morphing-ths)))
     (ensure-slot! 'townhall-bare (min (ht-int slots 'townhall-any) bare-cc))]
    [(Zerg)
     (define morphing-lair (max 0 (- (ht-int tot 'lair) (ht-int rdy 'lair))))
     (define morphing-hive (max 0 (- (ht-int tot 'hive) (ht-int rdy 'hive))))
     (ensure-slot! 'townhall-hatch
                   (min (ht-int slots 'townhall-any)
                        (max 0 (- (ht-int rdy 'hatchery) morphing-lair))))
     (ensure-slot! 'townhall-lair
                   (min (ht-int slots 'townhall-any)
                        (max 0 (- (ht-int rdy 'lair) morphing-hive))))]
    [else
     (ensure-slot! 'townhall-bare 0)])

  ;; Terran addon-aware facility queues (`-techlab`, `-reactor`, `-naked`, `-bare`)
  (for ([fac (in-list '(barracks factory starport))])
    (define tl-bldg (string->symbol (string-append (symbol->string fac) "-techlab")))
    (define rx-bldg (string->symbol (string-append (symbol->string fac) "-reactor")))
    (define tl-slot tl-bldg)
    (define rx-slot rx-bldg)
    (define nk-slot (string->symbol (string-append (symbol->string fac) "-naked")))
    (define bare-slot (string->symbol (string-append (symbol->string fac) "-bare")))

    (define n-fac (ht-int rdy fac))
    (define n-tl (min n-fac (count-equivalent-structures rdy tl-bldg)))
    (define n-rx (min (max 0 (- n-fac n-tl)) (ht-int rdy rx-bldg)))
    (define tot-addons
      (+ (count-equivalent-structures tot tl-bldg)
         (ht-int tot rx-bldg)))
    (define n-bare-for-addon (max 0 (- n-fac tot-addons)))
    (define n-naked-train (max 0 (- n-fac (max (+ n-tl n-rx) tot-addons))))

    (ensure-slot! tl-slot n-tl)
    ;; In SC2 LotV, a TechLab addon's internal research queue is disjoint from the parent
    ;; facility's unit-training queue (e.g. Factory trains Siege Tank while TechLab researches).
    (ensure-slot! (string->symbol (string-append (symbol->string tl-bldg) "-research")) n-tl)
    (ensure-slot! rx-slot (* 2 n-rx)) ; physics: Reactor provides 2 concurrent training queues
    (ensure-slot! nk-slot n-naked-train)
    (ensure-slot! bare-slot n-bare-for-addon)
    (unless (hash-has-key? slots fac)
      (hash-set! slots fac (+ (ht-int slots tl-slot)
                              (ht-int slots rx-slot)
                              (ht-int slots nk-slot)))))

  ;; Protoss production slots
  (define rdy-wg (ht-int rdy 'warp-gate))
  (define rdy-gw (ht-int rdy 'gateway))
  (ensure-slot! 'warp-gate rdy-wg)
  (cond
    [(and (hash? raw-open) (hash-has-key? raw-open 'gateway))
     (void)]
    [else
     (hash-set! slots 'gateway (+ rdy-gw (ht-int slots 'warp-gate)))])
  (ensure-slot! 'robotics-facility (ht-int rdy 'robotics-facility))
  (ensure-slot! 'stargate (ht-int rdy 'stargate))

  ;; Upgrade bays (ready count minus in-progress upgrades on that researcher)
  (define pending-upgs (macro-step-input-pending-upgrades input))
  (define busy-bays (make-hasheq))
  (for ([u (in-list (if (list? pending-upgs) pending-upgs '()))])
    (define bslot0 (sc2-upgrade-researcher-slot u))
    (define bslot
      (case bslot0
        [(barracks-techlab) 'barracks-techlab-research]
        [(factory-techlab)  'factory-techlab-research]
        [(starport-techlab) 'starport-techlab-research]
        [else bslot0]))
    (when bslot
      (hash-set! busy-bays bslot (add1 (hash-ref busy-bays bslot 0)))))
  (for ([tl-r (in-list '(barracks-techlab-research factory-techlab-research starport-techlab-research))])
    (unless (and (hash? raw-open) (hash-has-key? raw-open tl-r))
      (define cur (ht-int slots tl-r 0))
      (hash-set! slots tl-r (max 0 (- cur (hash-ref busy-bays tl-r 0))))))
  ;; Both Spires research flyer upgrades, but only a regular Spire can morph.
  ;; Live frames report both slots, even at zero. Without observations,
  ;; assign pending research to Greater Spires first, as in slot selection.
  (when (and (eq? race 'Zerg) (not (hash-has-key? slots 'spire)))
    (define pending (ht-int busy-bays 'spire))
    (define greater (ht-int rdy 'greater-spire))
    (ensure-slot! 'greater-spire (- greater pending))
    (define busy-greater (max 0 (- greater (ht-int slots 'greater-spire))))
    (ensure-slot! 'spire (- (ht-int rdy 'spire) (max 0 (- pending busy-greater)))))
  (for ([bay (in-list '(spawning-pool roach-warren baneling-nest evolution-chamber
                        hydralisk-den lurker-den infestation-pit ultralisk-cavern
                        engineering-bay armory ghost-academy fusion-core
                        forge cybernetics-core twilight-council robotics-bay
                        fleet-beacon templar-archive dark-shrine))])
    (define rdy-cnt (count-equivalent-structures rdy bay))
    (define busy-cnt (hash-ref busy-bays bay 0))
    (ensure-slot! bay (max 0 (- rdy-cnt busy-cnt))))

  ;; Morph parent unit pools
  (for ([u (in-list '(roach zergling hydralisk corruptor overlord high-templar))])
    (ensure-slot! u (count-equivalent-units units u)))

  ;; Only surplus parents are producers. Apply this once before any
  ;; controller can bid, including the build order and late bank flush.
  (when (and (eq? race 'Zerg) (positive? (ht-int slots 'corruptor)))
    (define fp (macro-step-input-perception input))
    (define live (if (frame-perception? fp) (fp-ally-count fp 'corruptor)
                     (count-equivalent-units units 'corruptor)))
    (define-values (air-limit shared)
      (anti-air-morph-limits input (min live (ht-int slots 'corruptor)) (ht-int slots 'hydralisk)))
    (hash-set! slots 'corruptor air-limit)
    (when shared (limit-anti-air-morphs! slots shared)))
  (for ([parent '(hydralisk corruptor)]
        [cap '(lurker-morph-capacity brood-lord-morph-capacity)]
        #:when (hash-has-key? slots cap))
    (hash-set! slots parent (min (ht-int slots parent) (ht-int slots cap)))
    (hash-remove! slots cap))
  slots)

(define (make-resource-ledger input
                              #:active-mules [active-mules 0]
                              #:rich-geysers [rich-geysers 0]
                              #:state-key [state-key #f])
  (define race (macro-step-input-race input))
  (define frame (macro-step-input-frame input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define mules (max active-mules (ht-int units 'mule)))
  (define r-bases (max 1 (ready-bases-for-race race rdy)))
  (define-values (r-geysers _pend-geysers _occ-vents r-rich)
    (mining-geyser-counts input rich-geysers))
  (define-values (m-rate g-rate)
    (compute-live-income-rates (macro-step-input-mineral-harvesters input)
                               (macro-step-input-gas-harvesters input)
                               #:ready-bases r-bases
                               #:active-mules mules
                               #:ready-geysers r-geysers
                               #:rich-geysers r-rich))
  (define sup-free
    (- (min SC2-MAX-SUPPLY (macro-step-input-supply-cap input))
       (macro-step-input-supply-used input)))
  (define slots (build-disjoint-open-slots input))
  (define next-free
    (if (hash? (macro-step-input-slot-next-free-sec input))
        (macro-step-input-slot-next-free-sec input)
        (hasheq)))
  (define ledger
    (resource-ledger
     frame
     race
     (max 0 (macro-step-input-minerals input))
     (max 0 (macro-step-input-gas input))
     sup-free
     m-rate
     g-rate
     slots
     next-free
     (macro-step-input-physical-refusals input)
     '()
     '()))
  (when (>= (macro-step-input-supply-cap input) SC2-MAX-SUPPLY)
    (hash-set! *ledger-at-max-supply-cap-table* ledger #t))
  (hash-set! *ledger-step-input-table* ledger input)
  (when state-key
    (define since-ht (hash-ref! *stale-short-slot-wait-table* state-key make-hasheq))
    (define stale-ht (make-hasheq))
    (for ([k (in-list (hash-keys since-ht))])
      (define w (ht-fl next-free k 0.0))
      (when (or (> (ht-int slots k 0) 0) (<= w 0.0) (> w 2.0) (< frame (hash-ref since-ht k 0))) ; governor-param: <= 2.0s synthetic placeholder bound
        (hash-remove! since-ht k)))
    (for ([(s raw-w) (in-hash next-free)] #:when (symbol? s))
      (define w (ht-fl next-free s 0.0))
      (when (and (= (ht-int slots s 0) 0) (> w 0.0) (<= w 2.0)) ; governor-param: <= 2.0s synthetic unbound-bay placeholder wait
        (define f0 (hash-ref! since-ht s (lambda () frame)))
        (when (> (- frame f0) 134) ; governor-param: > 6.0s (134f @ 22.4fps) repeated <= 2.0s wait confirms unbound placeholder
          (hash-set! stale-ht s #t))))
    (when (> (hash-count stale-ht) 0)
      (hash-set! *ledger-stale-slots-table* ledger stale-ht)))
  ledger)

(define (ledger-open-slot-count ledger slot-sym)
  (ht-int (resource-ledger-open-slots ledger) slot-sym 0))

(define (slot-has-active-reservation? ledger slot-sym)
  (for/or ([r (in-list (resource-ledger-reservations ledger))])
    (eq? (ledger-request-producer-slot (ledger-reservation-req r)) slot-sym)))

;; Resolves the concrete disjoint producer slot for a `sc2-tech-node` (or symbol).
(define (resolve-producer-slot-for-node ledger id)
  (define node (lookup-sc2-tech-node id))
  (cond
    [(not node) 'worker]
    [else
     (define kind (sc2-tech-node-kind node))
     (define raw-slot (sc2-tech-node-producer-slot node))
     (cond
       [(memq kind '(build expand)) 'worker]
       [(eq? kind 'research)
        (case raw-slot
          [(spire)
           (if (and (positive? (ledger-open-slot-count ledger 'greater-spire))
                    (or (zero? (ledger-open-slot-count ledger 'spire))
                        (not (slot-has-active-reservation? ledger 'greater-spire))))
               'greater-spire
               'spire)]
          [(barracks-techlab) 'barracks-techlab-research]
          [(factory-techlab)  'factory-techlab-research]
          [(starport-techlab) 'starport-techlab-research]
          [else raw-slot])]
       [(eq? kind 'addon)
        (case raw-slot
          [(barracks) 'barracks-bare]
          [(factory)  'factory-bare]
          [(starport) 'starport-bare]
          [else raw-slot])]
       [(eq? id 'orbital-command) 'townhall-bare]
       [(eq? id 'planetary-fortress) 'townhall-bare]
       [(eq? id 'lair) 'townhall-hatch]
       [(eq? id 'hive) 'townhall-lair]
       [(eq? raw-slot 'townhall) 'townhall-any]
       [(and (eq? kind 'train) (memq raw-slot '(barracks factory starport)))
        (define tl-s (string->symbol (string-append (symbol->string raw-slot) "-techlab")))
        (define rx-s (string->symbol (string-append (symbol->string raw-slot) "-reactor")))
        (define nk-s (string->symbol (string-append (symbol->string raw-slot) "-naked")))
        (define bare-s (string->symbol (string-append (symbol->string raw-slot) "-bare")))
        (if (memq tl-s (sc2-tech-node-prereqs node))
            tl-s
            (cond
              [(> (ledger-open-slot-count ledger rx-s) 0) rx-s]
              [(and (> (ledger-open-slot-count ledger nk-s) 0)
                    (not (slot-has-active-reservation? ledger bare-s)))
               nk-s]
              [(and (> (ledger-open-slot-count ledger tl-s) 0)
                    (not (slot-has-active-reservation? ledger tl-s)))
               tl-s]
              [(> (ledger-open-slot-count ledger nk-s) 0) nk-s]
              [else rx-s]))]
       [(and (eq? kind 'train) (eq? raw-slot 'gateway))
        (if (> (ledger-open-slot-count ledger 'warp-gate) 0)
            'warp-gate
            'gateway)]
       [else raw-slot])]))

;; Units consumed from `slot-sym` per 1 item of `req` (2 high-templar per archon, else 1).
(define (slot-units-per-item req)
  (if (and (eq? (ledger-request-id req) 'archon)
           (eq? (ledger-request-producer-slot req) 'high-templar))
      2 ; physics: 2 High Templar merge into 1 Archon
      1))

(define (limit-anti-air-morphs! slots remaining)
  (hash-set! slots 'anti-air-morphs remaining)
  (for ([parent '(corruptor hydralisk)])
    (hash-set! slots parent (min remaining (ht-int slots parent)))))

(define (shared-anti-air-slot? slots slot)
  (and (memq slot '(corruptor hydralisk)) (hash-has-key? slots 'anti-air-morphs)))

;; Computes remaining open count on `target-slot` if `req` commits `commit-cnt` items on `slot-b`,
;; modeling Terran/Zerg TownHall sub-pools (`'townhall-any` draws non-bare TownHalls first!).
(define (remaining-slots-after-commit slots slot-b used-b target-slot)
  (define cur-target (ht-int slots target-slot 0))
  (cond
    [(eq? slot-b target-slot)
     (- cur-target used-b)]
    [(and (shared-anti-air-slot? slots slot-b)
          (memq target-slot '(corruptor hydralisk)))
     (min cur-target (- (ht-int slots 'anti-air-morphs) used-b))]
    [(and (eq? slot-b 'townhall-any)
          (memq target-slot '(townhall-bare townhall-hatch townhall-lair)))
     (define tot-any (ht-int slots 'townhall-any 0))
     (define non-sub (max 0 (- tot-any cur-target)))
     (- cur-target (max 0 (- used-b non-sub)))]
    [(and (memq slot-b '(townhall-bare townhall-hatch townhall-lair))
          (eq? target-slot 'townhall-any))
     (- cur-target used-b)]
    [(and (eq? slot-b 'warp-gate) (eq? target-slot 'gateway))
     (- cur-target used-b)]
    [(and (eq? slot-b 'gateway) (eq? target-slot 'warp-gate))
     (define tot-gw (ht-int slots 'gateway 0))
     (define non-wg (max 0 (- tot-gw cur-target)))
     (- cur-target (max 0 (- used-b non-wg)))]
    [(or (and (eq? slot-b 'barracks-bare) (memq target-slot '(barracks-naked barracks)))
         (and (eq? slot-b 'factory-bare)  (memq target-slot '(factory-naked factory)))
         (and (eq? slot-b 'starport-bare) (memq target-slot '(starport-naked starport))))
     (- cur-target used-b)]
    [(or (and (eq? slot-b 'barracks-naked) (eq? target-slot 'barracks-bare))
         (and (eq? slot-b 'factory-naked)  (eq? target-slot 'factory-bare))
         (and (eq? slot-b 'starport-naked) (eq? target-slot 'starport-bare)))
     (define tot-nk (ht-int slots slot-b 0))
     (define non-bare (max 0 (- tot-nk cur-target)))
     (- cur-target (max 0 (- used-b non-bare)))]
    [else cur-target]))

(define (resource-wait-sec need avail rate)
  (define deficit (- (exact->inexact need) (exact->inexact avail)))
  (cond
    [(<= deficit 0.0) 0.0]
    [(<= rate 1e-9) +inf.0]
    [else (/ deficit rate)]))

(define (slot-busy-wait-sec ledger slot-sym)
  (if (> (ledger-open-slot-count ledger slot-sym) 0)
      0.0
      (ht-fl (resource-ledger-slot-next-free-sec ledger) slot-sym 0.0)))

;; Recomputes exact reservation ETAs against given `(avail-min, avail-gas, m-rate, g-rate)`.
(define (recompute-reservations-etas ledger
                                     #:avail-min [avail-min (resource-ledger-avail-min ledger)]
                                     #:avail-gas [avail-gas (resource-ledger-avail-gas ledger)])
  (define m-rate (resource-ledger-m-rate-sec ledger))
  (define g-rate (resource-ledger-g-rate-sec ledger))
  (let loop ([rs (resource-ledger-reservations ledger)]
             [prev-eta 0.0]
             [acc '()])
    (if (null? rs)
        (reverse acc)
        (let* ([r (car rs)]
               [req (ledger-reservation-req r)]
               [cm (ledger-reservation-cum-min-needed r)]
               [cg (ledger-reservation-cum-gas-needed r)]
               [s-wait (slot-busy-wait-sec ledger (ledger-request-producer-slot req))]
               [wm (resource-wait-sec cm avail-min m-rate)]
               [wg (resource-wait-sec cg avail-gas g-rate)]
               [eta (max prev-eta wm wg s-wait)])
          (loop (cdr rs)
                eta
                (cons (ledger-reservation req cm cg eta (ledger-reservation-locks-slot? r))
                      acc))))))

;; A spare research bay can start a different upgrade, never a second copy.
;; Read current claims directly so pruning releases them with their escrow.
(define (research-blocked? ledger req)
  (and (eq? (ledger-request-action-kind req) 'research)
       (let ([id (ledger-request-id req)]
             [input (hash-ref *ledger-step-input-table* ledger #f)])
         (define (same-upgrade? other)
           (and (eq? (ledger-request-action-kind other) 'research)
                (eq? (ledger-request-id other) id)))
         (or (not (= (ledger-request-count req) 1))
             (and input
                  (tech-satisfied? id
                                   (macro-step-input-ready-bldg-counts input)
                                   (macro-step-input-total-bldg-counts input)
                                   (macro-step-input-unit-counts input)
                                   (macro-step-input-researched-upgrades input)
                                   (macro-step-input-pending-upgrades input)))
             (ormap same-upgrade? (resource-ledger-committed-orders ledger))
             (for/or ([rv (in-list (resource-ledger-reservations ledger))])
               (same-upgrade? (ledger-reservation-req rv)))))))

;; Production can compete for the next minerals while the bank refills.
;; Spending still requires the full commitment check, including reservations.
(define (ledger-ready-except-minerals? ledger id slot gas supply [used-slots 1])
  (and (not (refusal-active? (resource-ledger-physical-refusals ledger)
                             id (resource-ledger-frame ledger)))
       (<= gas (resource-ledger-avail-gas ledger))
       (or (= supply 0) (<= supply (resource-ledger-avail-supply ledger)))
       (<= used-slots (ledger-open-slot-count ledger slot))))

;; Exact Forward Feasibility Slack + Slot Duration Non-Interference check for batch size `k`.
(define (can-commit-batch-without-delay? ledger req k)
  (define count-orig (max 1 (ledger-request-count req)))
  (define unit-m (quotient (ledger-request-min-cost req) count-orig))
  (define unit-g (quotient (ledger-request-gas-cost req) count-orig))
  (define unit-s (quotient (ledger-request-supply-cost req) count-orig))
  (define mb (* k unit-m))
  (define gb (* k unit-g))
  (define sb (* k unit-s))
  (define slot-b (ledger-request-producer-slot req))
  (define used-slots (* k (slot-units-per-item req)))
  (define db (exact->inexact (ledger-request-slot-duration-sec req)))
  (define avail-m (resource-ledger-avail-min ledger))
  (define avail-g (resource-ledger-avail-gas ledger))
  (define avail-s (resource-ledger-avail-supply ledger))
  (define m-rate (resource-ledger-m-rate-sec ledger))
  (define g-rate (resource-ledger-g-rate-sec ledger))
  (define slots (resource-ledger-open-slots ledger))
  (define tier-b (ledger-request-tier req))

  (and (not (research-blocked? ledger req))
       (<= mb avail-m)
       (ledger-ready-except-minerals? ledger (ledger-request-id req) slot-b gb sb used-slots)
       (let ([m-after (exact->inexact (- avail-m mb))]
             [g-after (exact->inexact (- avail-g gb))]
             [locked-per-slot (make-hasheq)])
         (let loop-resv ([rs (resource-ledger-reservations ledger)]
                         [bypassed-cm 0.0])
           (cond
             [(null? rs) #t]
             [else
              (define r (car rs))
              (define r-req (ledger-reservation-req r))
              (define r-slot (ledger-request-producer-slot r-req))
              (define r-used (* (ledger-request-count r-req) (slot-units-per-item r-req)))
              (define tau-j (ledger-reservation-eta-fund-sec r))
              (define cm-raw (ledger-reservation-cum-min-needed r))
              (define cg-raw (ledger-reservation-cum-gas-needed r))
              (define m-j (exact->inexact (ledger-request-min-cost r-req)))
              (define g-j (ledger-request-gas-cost r-req))
              (define cm-before-j (max 0.0 (- cm-raw bypassed-cm)))
              (define wm-j (resource-wait-sec cm-before-j avail-m m-rate))
              (define wg-j (resource-wait-sec cg-raw avail-g g-rate))
              ;; Cross-resource gas-locking-minerals bypass: a 0-gas candidate (`gb = 0`) is not
              ;; starved by an ahead reservation `j` that is strictly gas-bottlenecked
              ;; (`wg_j > max(3.5, wm_j + 2.5)`).
              (define gas-bottlenecked-j?
                (and (= gb 0)
                     (> g-j 0)
                     (> wg-j (max 3.5 (+ wm-j 2.5))))) ; physics: > 3.5s gas wait & > 2.5s slower than minerals
              (define cur-on-rslot (ht-int slots r-slot 0))
              (define multi-slot-pool?
                (memq r-slot '(larva warp-gate gateway barracks
                               barracks-reactor barracks-naked
                               factory-reactor factory-naked
                               starport-reactor starport-naked
                               townhall-any townhall)))
              (when (ledger-reservation-locks-slot? r)
                (define eff-r-lock
                  (cond
                    [(and gas-bottlenecked-j? multi-slot-pool? (>= cur-on-rslot 2))
                     0] ; physics: >= 2 free multi-slot / Reactor / WarpGate / Larva slots stay open while gas waits
                    [(and gas-bottlenecked-j? (>= cur-on-rslot 2))
                     (min 1 r-used)] ; physics: keep at most 1 TechLab or singleton slot reserved while gas waits
                    [else r-used]))
                (when (> eff-r-lock 0)
                  (hash-set! locked-per-slot r-slot (+ eff-r-lock (hash-ref locked-per-slot r-slot 0)))))

              ;; T0-survival emergency actions may preempt lower-tier reservations, EXCEPT
              ;; T1-core tech/enabler reservations (`armory`, `cybernetics-core`, `lair`, etc.)
              ;; unless `imminent-home-danger?` with `army_parity < 0.85` (`ledger-crisis-preempt?`)
              ;; or hard 0-supply deadlock (`'supply-unblock`), and EXCEPT active supply-provider
              ;; escrows when a supply-consuming unit (`sb > 0`) would leave <= 4 free supply.
              (define r-aa-tech-protected?
                (and (memq (ledger-request-id r-req)
                           '(fleet-beacon stargate spire greater-spire hydralisk-den lair hive
                             starport starport-techlab fusion-core armory cybernetics-core))
                     (not (eq? (ledger-request-reason req) 'supply-unblock))))
              (define r-gas-funded-upg-protected?
                (and (eq? (ledger-request-action-kind r-req) 'research)
                     (>= g-j 100) ; sc2-constant: >= 100G combat/scaling upgrade research
                     (>= avail-g cg-raw) ; physics: 100% of Vespene cost already banked in hand (0s gas wait)
                     (not (eq? (ledger-request-reason req) 'supply-unblock))))
              (define t1-tech-protected?
                (and (eq? (ledger-request-tier r-req) 'T1-core)
                     (memq (ledger-request-action-kind r-req) '(build morph-bldg addon research))
                     (not (eq? (ledger-request-reason req) 'supply-unblock))
                     (or r-aa-tech-protected?
                         r-gas-funded-upg-protected?
                         (not (ledger-crisis-preempt? ledger)))))
              (define supply-resv-protected?
                (and (eq? (ledger-request-controller r-req) 'supply)
                     (> sb 0)
                     (<= (- avail-s sb) 4))) ; physics: supply-consuming unit leaving <= 4 free supply preserves provider escrow
              (cond
                [(and (eq? tier-b 'T0-survival)
                      (not (eq? (ledger-request-tier r-req) 'T0-survival))
                      (not t1-tech-protected?)
                      (not supply-resv-protected?))
                 (loop-resv (cdr rs) (+ bypassed-cm m-j))] ; physics: preempted reservation releases its m_j from downstream cumulative cm_raw
                [else
                 (define exclude-mj?
                   (and gas-bottlenecked-j?
                        (or (and (> m-rate 1e-9)
                                 (>= (+ m-after (* m-rate wg-j) 1e-6) cm-before-j)) ; physics: mineral income replenishes m_j before wg_j finishes
                            (and (>= (+ m-after 1e-6) cm-before-j)
                                 (>= (+ m-after 1e-6) (max m-j 250.0)))))) ; physics: post-spend bank still covers ahead m_j & >= 250M infra/tech floor
                 (define next-bypassed-cm
                   (if exclude-mj? (+ bypassed-cm m-j) bypassed-cm))
                 (define eff-cm (max 0.0 (- cm-raw next-bypassed-cm)))

                 ;; 1. Slot Duration Non-Interference (`worker` slot has db = 0.0 and abundance)
                 (define rem-on-rslot (remaining-slots-after-commit slots slot-b used-slots r-slot))
                 (define touches-rslot? (< rem-on-rslot cur-on-rslot))
                 (define needed-locks (hash-ref locked-per-slot r-slot 0))
                 (define slot-ok?
                   (or (not touches-rslot?)
                       (eq? r-slot 'worker)
                       (and gas-bottlenecked-j? multi-slot-pool? (>= cur-on-rslot 2))
                       (>= rem-on-rslot needed-locks)
                       (<= db (+ tau-j 1e-9))))

                 ;; 2. Zero-Delay Resource Slack (`eta_after <= eta_before`)
                 (define larva-blocked-supply-vs-upg?
                   (and (eq? r-slot 'larva)
                        (= cur-on-rslot 0) ; physics: 0 Larvae available right now (ahead Overlord is slot-blocked, not resource-ready)
                        (not touches-rslot?)
                        (= sb 0) ; physics: candidate consumes 0 supply
                        (eq? (ledger-request-action-kind req) 'research)
                        (>= gb 150) ; sc2-constant: >= 150G scaling upgrade research with 100% Vespene in hand
                        (> m-rate 1e-9)))
                 (define min-ok?
                   (cond
                     [(or (= mb 0) (<= eff-cm 0.0)) #t]
                     [larva-blocked-supply-vs-upg?
                      (>= (+ m-after (* m-rate 4.5) 1e-6) eff-cm)] ; physics: 4.5s Larva spawn horizon replenishes 100M Overlord minerals
                     [(<= tau-j MACRO-ANTI-ZENO-LOCK-SEC)
                      (>= (+ m-after 1e-9) eff-cm)]
                     [(<= m-rate 1e-9)
                      (>= (+ m-after 1e-9) eff-cm)]
                     [else
                      (>= (+ m-after (* m-rate tau-j) 1e-6) eff-cm)]))
                 (define gas-ok?
                   (cond
                     [(or (= gb 0) (<= cg-raw 0.0)) #t]
                     [(<= tau-j MACRO-ANTI-ZENO-LOCK-SEC)
                      (>= (+ g-after 1e-9) cg-raw)]
                     [(<= g-rate 1e-9)
                      (>= (+ g-after 1e-9) cg-raw)]
                     [else
                      (>= (+ g-after (* g-rate tau-j) 1e-6) cg-raw)]))
                 (and slot-ok?
                      min-ok?
                      gas-ok?
                      (loop-resv (cdr rs) next-bypassed-cm))])])))))

(define (ledger-can-commit-without-delay? ledger req)
  (can-commit-batch-without-delay? ledger req (max 1 (ledger-request-count req))))

(define (decrement-coupled-slots! slots slot-b used-b)
  (define cur (ht-int slots slot-b 0))
  (hash-set! slots slot-b (max 0 (- cur used-b)))
  (cond
    [(shared-anti-air-slot? slots slot-b)
     (limit-anti-air-morphs! slots (max 0 (- (ht-int slots 'anti-air-morphs) used-b)))]
    [(eq? slot-b 'townhall-any)
     (hash-set! slots 'townhall (ht-int slots 'townhall-any 0))
     (for ([sub (in-list '(townhall-bare townhall-hatch townhall-lair))])
       (define sub-cur (ht-int slots sub 0))
       (when (> sub-cur (ht-int slots 'townhall-any 0))
         (hash-set! slots sub (ht-int slots 'townhall-any 0))))]
    [(memq slot-b '(townhall-bare townhall-hatch townhall-lair))
     (define new-any (max 0 (- (ht-int slots 'townhall-any 0) used-b)))
     (hash-set! slots 'townhall-any new-any)
     (hash-set! slots 'townhall new-any)]
    [(eq? slot-b 'warp-gate)
     (hash-set! slots 'gateway (max 0 (- (ht-int slots 'gateway 0) used-b)))]
    [(eq? slot-b 'gateway)
     (define new-gw (ht-int slots 'gateway 0))
     (when (> (ht-int slots 'warp-gate 0) new-gw)
       (hash-set! slots 'warp-gate new-gw))]
    [(memq slot-b '(barracks-reactor barracks-naked barracks-techlab))
     (hash-set! slots 'barracks (max 0 (- (ht-int slots 'barracks 0) used-b)))
     (when (and (eq? slot-b 'barracks-naked)
                (> (ht-int slots 'barracks-bare 0) (ht-int slots 'barracks-naked 0)))
       (hash-set! slots 'barracks-bare (ht-int slots 'barracks-naked 0)))]
    [(memq slot-b '(factory-reactor factory-naked factory-techlab))
     (hash-set! slots 'factory (max 0 (- (ht-int slots 'factory 0) used-b)))
     (when (and (eq? slot-b 'factory-naked)
                (> (ht-int slots 'factory-bare 0) (ht-int slots 'factory-naked 0)))
       (hash-set! slots 'factory-bare (ht-int slots 'factory-naked 0)))]
    [(memq slot-b '(starport-reactor starport-naked starport-techlab))
     (hash-set! slots 'starport (max 0 (- (ht-int slots 'starport 0) used-b)))
     (when (and (eq? slot-b 'starport-naked)
                (> (ht-int slots 'starport-bare 0) (ht-int slots 'starport-naked 0)))
       (hash-set! slots 'starport-bare (ht-int slots 'starport-naked 0)))]
    [(eq? slot-b 'barracks-bare)
     (hash-set! slots 'barracks-naked (max 0 (- (ht-int slots 'barracks-naked 0) used-b)))
     (hash-set! slots 'barracks (max 0 (- (ht-int slots 'barracks 0) used-b)))]
    [(eq? slot-b 'factory-bare)
     (hash-set! slots 'factory-naked (max 0 (- (ht-int slots 'factory-naked 0) used-b)))
     (hash-set! slots 'factory (max 0 (- (ht-int slots 'factory 0) used-b)))]
    [(eq? slot-b 'starport-bare)
     (hash-set! slots 'starport-naked (max 0 (- (ht-int slots 'starport-naked 0) used-b)))
     (hash-set! slots 'starport (max 0 (- (ht-int slots 'starport 0) used-b)))])
  (void))

;; W72-P0-1: Prevent Step-5a premature/concurrent tech builds (which `infra-scaler`'s
;; `prune-midgame-tech-concurrency!` would delete and refund at the end of the step)
;; from phantom-draining `avail-min` ahead of Step-6 combat unit production.
(define RL-ZERG-EXTRA-MIDGAME-TECH-SYMS
  '(lurker-den lurker-den-mp spire infestation-pit ultralisk-cavern))

(define (premature-concurrent-tech-blocked? ledger req)
  (and (goal-directive? (ledger-neural-directive ledger))
       (eq? (ledger-request-controller req) 'counter-comp)
       (memq (ledger-request-action-kind req) '(build morph-bldg research))
       (let ([inp (hash-ref *ledger-step-input-table* ledger #f)])
         (and (macro-step-input? inp)
              (let* ([id (ledger-request-id req)]
                     [akind (ledger-request-action-kind req)]
                     [race (macro-step-input-race inp)]
                     [frame (macro-step-input-frame inp)]
                     [sec (/ (exact->inexact frame) SC2-FASTER-FPS)]
                     [rdy (macro-step-input-ready-bldg-counts inp)]
                     [tot (macro-step-input-total-bldg-counts inp)]
                     [units (macro-step-input-unit-counts inp)]
                     [fp (macro-step-input-perception inp)]
                     [owm (macro-step-input-owm inp)]
                     [sum (cond [(opponent-world-summary? owm) owm]
                                [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
                                [else #f])]
                     [workers (+ (macro-step-input-mineral-harvesters inp)
                                 (macro-step-input-gas-harvesters inp))]
                     [ally-sup (if (and (frame-perception? fp) (> (fp-ally-army-supply fp) 0.0))
                                   (exact->inexact (fp-ally-army-supply fp))
                                   (max 0.0 (exact->inexact (- (macro-step-input-supply-used inp) workers))))]
                     [cal-u (if (opponent-world-model? owm) (owm-calibrated-unit-counts owm) (hasheq))]
                     [kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq))]
                     [kn-b (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))]
                     [en-u (lambda (s)
                             (max (ht-fl cal-u s 0.0)
                                  (ht-fl kn-u s 0.0)
                                  (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))]
                     [en-b (lambda (bs)
                             (max (ht-int kn-b bs 0)
                                  (if (frame-perception? fp) (fp-enemy-count fp bs) 0)))]
                     [enemy-air-threat?
                      (or (for/or ([s (in-list '(mutalisk corruptor brood-lord viper viking viking-fighter
                                                 banshee liberator liberator-ag battlecruiser raven
                                                 phoenix void-ray oracle carrier tempest mothership))])
                            (>= (en-u s) 1.0)) ; physics: >= 1 confirmed armed enemy flyer
                          (for/or ([bs (in-list '(spire greater-spire stargate fleet-beacon fusion-core starport-techlab))])
                            (> (en-b bs) 0))
                          (let ([anc-rl (macro-step-input-anchors-xy inp)])
                            (and (hash? anc-rl) (> (ht-fl anc-rl 'enemy-capital-air-count 0.0) 0.0)))
                          (and owm
                               (>= (owm-signals-capital-air-share
                                    (if (owm-control-signals? owm) owm (owm-build-control-signals owm)))
                                   0.25)))]) ; governor-param: >= 25% OWM capital-air share
                (cond
                  [(and (eq? akind 'research)
                        (eq? race 'Zerg)
                        (>= sec 240.0) ; pro-data: >= 4:00 opening-to-midgame benchmark window
                        (< sec 362.0)  ; pro-data: < 6:02 (362s) preserves 6:00 Roach/Hydra standing-army & Drone benchmark
                        (< ally-sup 22.0)) ; pro-data: < 22.0 combat supply builds standing army before 3rd parallel 100-150M upgrade
                   (or (and (eq? id 'centrifical-hooks)
                            (< (count-equivalent-units units 'baneling) 4)) ; pro-data: field >= 4 Banelings or >= 22 sup before 150M/150G Hooks pre-6:02
                       (and (memq id '(grooved-spines muscular-augments))
                            (< (count-equivalent-units units 'hydralisk) 4)) ; pro-data: field >= 4 Hydralisks before 100M/100G Hydra range/speed pre-6:02
                       (and (eq? id 'pneumatized-carapace)
                            (not (or (and (frame-perception? fp) (pair? (frame-perception-enemy-cloaked-or-burrowed fp)))
                                     (for/or ([cs (in-list '(dark-templar banshee ghost lurker lurker-mp widow-mine widow-mine-burrowed))])
                                       (>= (en-u cs) 1.0)) ; physics: >= 1 confirmed cloaked/burrowed enemy
                                     (for/or ([cbs (in-list '(dark-shrine ghost-academy lurker-den lurker-den-mp))])
                                       (> (en-b cbs) 0)))))
                       (and (eq? id 'zerg-ground-armor-1)
                            (let ([pu (macro-step-input-pending-upgrades inp)])
                              (and (list? pu)
                                   (or (memq 'zerg-missile-weapons-1 pu)
                                       (memq 'zerg-melee-weapons-1 pu))))))]
                  [(and (eq? akind 'research)
                        (eq? race 'Zerg)
                        (eq? (macro-step-input-enemy-race inp) 'Zerg)
                        (>= sec 240.0) ; pro-data: >= 4:00 midgame ZvZ Roach/Hydra army-first window
                        (< sec 482.0)  ; pro-data: < 8:02 (482s) fields ZvZ Roach/Hydra core before secondary upgrades
                        (< ally-sup 42.0)) ; pro-data: < 42.0 combat supply prioritizes Roach/Hydra bodies
                   (or (eq? id 'burrow)
                       (and (eq? id 'centrifical-hooks)
                            (< (count-equivalent-units units 'baneling) 6)))] ; pro-data: < 6 Banelings in ZvZ fields Roach/Hydra core before 150M/150G Hooks
                  [(eq? akind 'research) #f]
                  [(and (eq? race 'Zerg)
                        (eq? id 'evolution-chamber)
                        (>= sec 240.0) ; pro-data: >= 4:00 opening-to-midgame benchmark window
                        (< sec 362.0)  ; pro-data: < 6:02 (362s) preserves 6:00 Zerg Drone & standing-army benchmark before 2nd Evo
                        (< ally-sup 22.0) ; pro-data: < 22.0 combat supply trains army before 2nd Evolution Chamber
                        (< workers 54)) ; pro-data: matches infra-scaler >= 54w peaceful dual-Evo gate
                   (>= (count-equivalent-structures tot 'evolution-chamber) 1)]
                  [(and (eq? race 'Terran)
                        (< sec 362.0) ; pro-data: < 6:02 (362s) preserves 6:00 3-base standing army benchmark
                        (< ally-sup 28.0) ; pro-data: < 28.0 combat supply trains army before 2nd EBay / Armory
                        (not enemy-air-threat?))
                   (or (eq? id 'armory)
                       (and (eq? id 'engineering-bay)
                            (>= (count-equivalent-structures tot 'engineering-bay) 1)))]
                  [(and (eq? race 'Zerg)
                        (eq? id 'baneling-nest)
                        (>= sec 240.0) ; pro-data: >= 4:00 midgame tech-concurrency discipline window
                        (< sec 450.0)  ; pro-data: < 7:30 (450s) redundant-branch discipline
                        (< ally-sup 36.0)) ; pro-data: < 36.0 standing combat supply fields existing Roach/Hydra army before 3rd tech branch
                   (define multi-rax-bio-bn?
                     (>= (+ (en-b 'barracks) (en-b 'barracks-flying)) 5)) ; pro-data: >= 5 Rax Bio pressure
                   (and (not multi-rax-bio-bn?)
                        (> (count-equivalent-structures tot 'roach-warren) 0)
                        (or (< (+ (count-equivalent-units units 'roach)
                                  (count-equivalent-units units 'ravager))
                               6) ; pro-data: field >= 6 Roaches/Ravagers before adding Baneling Nest pre-7:30
                            (> (count-equivalent-structures tot 'hydralisk-den) 0)))]
                  [(and (eq? race 'Zerg)
                        (memq id RL-ZERG-EXTRA-MIDGAME-TECH-SYMS)
                        (>= sec 240.0) ; pro-data: >= 4:00 midgame tech-concurrency discipline window
                        (<= sec 490.0) ; pro-data: <= 8:10 midgame tech-concurrency discipline window
                        (< ally-sup 45.0)) ; pro-data: < 45.0 standing combat supply below Zerg midgame parity
                   (define multi-rax-bio?
                     (>= (+ (en-b 'barracks) (en-b 'barracks-flying)) 5)) ; pro-data: >= 5 Rax Bio pressure
                   (define enemy-splash-caster?
                     (or (> (+ (en-u 'high-templar) (en-u 'archon) (en-u 'colossus) (en-u 'disruptor)) 0.0)
                         (>= (+ (en-u 'siege-tank) (en-u 'siege-tank-sieged)) 3.0))) ; physics: active ground splash/siege
                   (define exempt?
                     (or (and (eq? id 'spire) enemy-air-threat?)
                         (and (memq id '(lurker-den lurker-den-mp))
                              (or multi-rax-bio? enemy-splash-caster?))))
                   (define inprog-ztech
                     (+ (for/sum ([ts (in-list '(roach-warren baneling-nest hydralisk-den lurker-den spire infestation-pit ultralisk-cavern))])
                          (max 0 (- (count-equivalent-structures tot ts) (count-equivalent-structures rdy ts))))
                        (for/sum ([cr (in-list (resource-ledger-committed-orders ledger))]
                                  #:when (and (memq (ledger-request-action-kind cr) '(build morph-bldg))
                                              (memq (ledger-request-id cr) RL-ZERG-EXTRA-MIDGAME-TECH-SYMS)))
                          1)))
                   (and (not exempt?)
                        (or (>= inprog-ztech 1) ; governor-param: max 1 concurrent in-progress Zerg extra tech structure below parity
                            (and (< sec 450.0) ; pro-data: pre-7:30 (450s) Hive redundant-branch discipline
                                 (memq id '(infestation-pit ultralisk-cavern)))
                            (and (< sec (if (eq? (macro-step-input-enemy-race inp) 'Zerg) 482.0 450.0)) ; pro-data: ZvZ < 8:02 / non-ZvZ < 7:30 fields Hydralisks before Lurker Den
                                 (memq id '(lurker-den lurker-den-mp))
                                 (< (count-equivalent-units units 'hydralisk)
                                    (if (eq? (macro-step-input-enemy-race inp) 'Zerg) 6 4)))))] ; pro-data: >= 6 Hydras in ZvZ / >= 4 non-ZvZ before Lurker Den
                  [else #f]))))))

;; A read-only sizing pass and the actual commit share the same reservation checks.
(define (ledger-max-committable-count ledger req)
  (define max-k (max 1 (ledger-request-count req)))
  (cond
    [(premature-concurrent-tech-blocked? ledger req) 0]
    [(and (> max-k 1) (memq (ledger-request-action-kind req) '(train morph-unit)))
     (let loop ([k max-k])
       (cond
         [(<= k 0) 0]
         [(can-commit-batch-without-delay? ledger req k) k]
         [else (loop (sub1 k))]))]
    [(can-commit-batch-without-delay? ledger req max-k) max-k]
    [else 0]))

;; Commit the largest feasible batch and update reservation ETAs.
(define (ledger-try-commit! ledger req)
  (define max-k (max 1 (ledger-request-count req)))
  (define chosen-k (ledger-max-committable-count ledger req))
  (cond
    [(<= chosen-k 0) #f]
    [else
     (define unit-m (quotient (ledger-request-min-cost req) max-k))
     (define unit-g (quotient (ledger-request-gas-cost req) max-k))
     (define unit-s (quotient (ledger-request-supply-cost req) max-k))
     (define mb (* chosen-k unit-m))
     (define gb (* chosen-k unit-g))
     (define sb (* chosen-k unit-s))
     (define committed-req
       (if (= chosen-k max-k)
           req
           (ledger-request (ledger-request-id req)
                           (ledger-request-controller req)
                           (ledger-request-tier req)
                           (ledger-request-action-kind req)
                           mb
                           gb
                           sb
                           (ledger-request-producer-slot req)
                           (ledger-request-slot-duration-sec req)
                           chosen-k
                           (ledger-request-hint-xy req)
                           (ledger-request-reason req))))
     (set-resource-ledger-avail-min! ledger (max 0 (- (resource-ledger-avail-min ledger) mb)))
     (set-resource-ledger-avail-gas! ledger (max 0 (- (resource-ledger-avail-gas ledger) gb)))
     (set-resource-ledger-avail-supply! ledger (- (resource-ledger-avail-supply ledger) sb))
     (decrement-coupled-slots! (resource-ledger-open-slots ledger)
                               (ledger-request-producer-slot committed-req)
                               (* chosen-k (slot-units-per-item committed-req)))
     (set-resource-ledger-committed-orders!
      ledger
      (cons committed-req (resource-ledger-committed-orders ledger)))
     (when (pair? (resource-ledger-reservations ledger))
       (set-resource-ledger-reservations! ledger (recompute-reservations-etas ledger)))
     committed-req]))

(define (rebuild-ledger-reservations! ledger kept-rs)
  (define-values (_cm _cg rebuilt)
    (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-rs)])
      (define rq (ledger-reservation-req rv))
      (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
      (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
      (values ncm ncg
              (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv))
                    acc))))
  (set-resource-ledger-reservations! ledger (reverse rebuilt))
  (set-resource-ledger-reservations! ledger (recompute-reservations-etas ledger)))

;; Defense and the opening can need the same building. Protect only the
;; first opening reservation, preserving its position, cost, ETA and slot.
(define (ledger-protect-opening-building! ledger sym)
  (define rs (resource-ledger-reservations ledger))
  (define target
    (for/first ([rv (in-list rs)]
                #:do [(define req (ledger-reservation-req rv))]
                #:when (and (eq? (ledger-request-id req) sym)
                            (eq? (ledger-request-controller req) 'bo)
                            (eq? (ledger-request-action-kind req) 'build)))
      rv))
  (when (and target (eq? (ledger-request-tier (ledger-reservation-req target)) 'T1-core))
    (define protected
      (struct-copy ledger-request (ledger-reservation-req target) [tier 'T0-survival]))
    (set-resource-ledger-reservations!
     ledger (for/list ([rv (in-list rs)])
              (if (eq? rv target) (struct-copy ledger-reservation rv [req protected]) rv)))))

(define (ledger-prune! ledger drop?)
  ;; Visit funded orders oldest first, then reservations in funding order.
  ;; A policy can count retained work without handling refunds itself.
  (define kept
    (for/fold ([acc '()]) ([req (in-list (reverse (resource-ledger-committed-orders ledger)))])
      (if (drop? req) acc (cons req acc))))
  (ledger-retain-orders! ledger kept)
  (define rs (resource-ledger-reservations ledger))
  (define keep-rs (filter (lambda (rv) (not (drop? (ledger-reservation-req rv)))) rs))
  (when (< (length keep-rs) (length rs))
    (rebuild-ledger-reservations! ledger keep-rs)))

;; Only allow deletion or proportional batch reduction. A new purchase
;; must go through ledger-try-commit! even if it would cost less.
(define (ledger-retain-orders! ledger kept)
  (define old (resource-ledger-committed-orders ledger))
  (unless (equal? old kept)
    (define (reduced? a b)
      (define n (ledger-request-count a))
      (define k (ledger-request-count b))
      (and (< 0 k n)
           (equal? b (struct-copy ledger-request a
                                  [count k]
                                  [min-cost (* k (/ (ledger-request-min-cost a) n))]
                                  [gas-cost (* k (/ (ledger-request-gas-cost a) n))]
                                  [supply-cost (* k (/ (ledger-request-supply-cost a) n))]))))
    (let check ([before old] [after kept])
      (unless (null? after)
        (when (null? before)
          (error 'ledger-retain-orders! "expected an ordered subset of committed requests"))
        (check (cdr before)
               (if (or (eq? (car before) (car after)) (reduced? (car before) (car after)))
                   (cdr after) after))))
    ;; Sub-pools overlap. Replay both sets using the commit path and apply
    ;; only the difference, preserving any unrelated physical slot holds.
    (define initial (build-disjoint-open-slots (hash-ref *ledger-step-input-table* ledger)))
    (define (remaining orders)
      (define slots (hash-copy initial))
      (for ([rq (in-list (reverse orders))])
        (decrement-coupled-slots! slots (ledger-request-producer-slot rq)
                                  (* (ledger-request-count rq) (slot-units-per-item rq))))
      slots)
    (define before (remaining old))
    (define after (remaining kept))
    (define slots (resource-ledger-open-slots ledger))
    (for ([(slot n) (in-hash after)])
      (define delta (- n (ht-int before slot 0)))
      (when (positive? delta)
        (hash-set! slots slot (+ delta (ht-int slots slot 0)))))
    (define (refund cost)
      (- (for/sum ([rq (in-list old)]) (cost rq))
         (for/sum ([rq (in-list kept)]) (cost rq))))
    (set-resource-ledger-avail-min! ledger (+ (resource-ledger-avail-min ledger) (refund ledger-request-min-cost)))
    (set-resource-ledger-avail-gas! ledger (+ (resource-ledger-avail-gas ledger) (refund ledger-request-gas-cost)))
    (set-resource-ledger-avail-supply! ledger (+ (resource-ledger-avail-supply ledger) (refund ledger-request-supply-cost)))
    ;; Preserve funding deadlines for unchanged reservations. The refund
    ;; is slack for a replacement order. Advancing deadlines here would
    ;; starve that order when a speculative build is pruned every step.
    ;; A purchase or a change to the reservation list recomputes the ETAs.
    (set-resource-ledger-committed-orders! ledger kept)))

;; Places a time-horizon reservation when `req` is fundable within its tier horizon `H_max`.
;; Midgame expansions (`action-kind = 'expand`, `controller != 'bo`) require missing minerals
;; to fund within `<= 12.0s` (`missing_min / max(4.0, m_rate) <= 12.0s`) so `sav=nexus/cc`
;; never imposes a 40-80s hard mineral freeze across combat and infrastructure queues.
(define (ledger-reserve! ledger req)
  (cond
    ;; A protected parent has no queue completion time.
    [(and (memq (ledger-request-producer-slot req) '(corruptor hydralisk))
          (> (ledger-request-count req)
             (ledger-open-slot-count ledger (ledger-request-producer-slot req)))) #f]
    [(research-blocked? ledger req) #f]
    [(premature-concurrent-tech-blocked? ledger req) #f]
    [else
     (ledger-reserve-core! ledger req)]))

(define (ledger-reserve-core! ledger req)
  (define id (ledger-request-id req))
  (define tier (ledger-request-tier req))
  (define akind (ledger-request-action-kind req))
  (define is-expand? (eq? akind 'expand))
  (define is-bo-expand? (and is-expand? (eq? (ledger-request-controller req) 'bo)))
  (define ndir (ledger-neural-directive ledger))
  (define fsim (and (goal-directive? ndir) (goal-directive-flow-simplex ndir)))
  (define sp-ht (and (goal-directive? ndir) (goal-directive-shadow-prices ndir)))
  (define w-exp-sim  (if (and (flvector? fsim) (>= (flvector-length fsim) 6)) (flvector-ref fsim 1) 0.16)) ; governor-param: neutral 6-way expand share
  (define w-army-sim (if (and (flvector? fsim) (>= (flvector-length fsim) 6)) (flvector-ref fsim 2) 0.20)) ; governor-param: neutral 6-way army share
  (define w-pinf-sim (if (and (flvector? fsim) (>= (flvector-length fsim) 6)) (flvector-ref fsim 3) 0.14)) ; governor-param: neutral 6-way primary-infra share
  (define w-tinf-sim (if (and (flvector? fsim) (>= (flvector-length fsim) 6)) (flvector-ref fsim 4) 0.15)) ; governor-param: neutral 6-way tech-infra share
  (define w-tupg-sim (if (and (flvector? fsim) (>= (flvector-length fsim) 6)) (flvector-ref fsim 5) 0.15)) ; governor-param: neutral 6-way tech-upgrades share
  (define sp-min  (if (hash? sp-ht) (exact->inexact (hash-ref sp-ht 'min-bank 0.0)) 0.0))
  (define sp-tech (if (hash? sp-ht) (exact->inexact (hash-ref sp-ht 'tech 0.0)) 0.0))
  (define sp-army (if (hash? sp-ht) (exact->inexact (hash-ref sp-ht 'army-parity 0.0)) 0.0))
  (define g-exp-act
    (let ([ga (and (goal-directive? ndir) (goal-directive-activations ndir))])
      (if (goal-activations? ga) (goal-activations-expand ga) 0.50))) ; governor-param: neutral 0.50 expand head activation
  (define neural-expand-horizon
    (if (goal-directive? ndir)
        (let* ([combat-tech-share (+ w-army-sim w-tinf-sim w-tupg-sim)]
               [exp-scale
                (cond
                  [(and (< g-exp-act 0.25) (< w-exp-sim 0.06) (>= combat-tech-share 0.68)) ; governor-param: acute neural army+tech spike (<0.25 expand head, <6% expand, >=68% combat+tech)
                   (clamp-fl (+ 0.25 (* 3.50 w-exp-sim) (* -0.40 (max 0.0 sp-army)))
                             (if (eq? (resource-ledger-race ledger) 'Zerg) 0.62 0.25)
                             0.65)] ; governor-param: 3.0..7.8s tightened spike horizon (7.4s Zerg Larva Hatchery floor)
                  [(and (< g-exp-act 0.25) (< w-exp-sim 0.16) (>= w-army-sim 0.30) (>= combat-tech-share 0.75)) ; governor-param: active combat+tech spike (<0.25 expand head, >=30% army, >=75% combat+tech)
                   (clamp-fl (+ 0.15 (* 1.40 w-exp-sim) (* -0.18 (max 0.0 sp-army)))
                             (if (eq? (resource-ledger-race ledger) 'Zerg) 0.62 0.12)
                             0.65)] ; governor-param: 1.44..7.8s paced combat-first expand save window (7.4s Zerg Larva Hatchery floor)
                  [else
                   (clamp-fl (+ 0.92 (* 1.60 w-exp-sim) (* -0.35 (max 0.0 sp-army))) 1.00 1.50)])]) ; governor-param: 12.0..18.0s normal/proactive expand horizon
          (* MACRO-EXPAND-RESERVE-HORIZON exp-scale))
        MACRO-EXPAND-RESERVE-HORIZON))
  (define neural-research-mult
    (if (goal-directive? ndir)
        (clamp-fl (+ 0.80 (* 1.60 w-tupg-sim) (* 1.10 sp-tech)) 0.65 1.35) ; governor-param: simplex + tech shadow-price research horizon multiplier
        1.0))
  (define neural-core-mult
    (cond
      [(not (goal-directive? ndir)) 1.0]
      [(eq? akind 'research) neural-research-mult]
      [(memq akind '(build morph-bldg addon))
       (if (> (ledger-request-gas-cost req) 0)
           (clamp-fl (+ 0.70 (* 1.90 w-tinf-sim) (* 1.10 sp-tech)
                        (* -0.50 (max 0.0 (- w-army-sim 0.55))))
                     0.45 1.35) ; governor-param: tech-infra simplex + shadow-price escrow multiplier
           (clamp-fl (+ 0.65 (* 2.00 w-pinf-sim)
                        (* -0.60 (max 0.0 sp-min)))
                     0.40 1.25))] ; governor-param: primary-infra simplex + mineral shadow-price escrow multiplier
      [else 1.0]))
  (define h-max
    (cond
      [(eq? tier 'T0-survival)
       MACRO-SURVIVAL-RESERVE-HORIZON]
      [is-bo-expand?
       MACRO-BO-EXPAND-RESERVE-HORIZON]
      [is-expand?
       neural-expand-horizon]
      [(and (eq? tier 'T1-core)
            (eq? akind 'research)
            (>= (ledger-request-gas-cost req) 150)) ; physics: >= 150G +2/+3 upgrades (175..300G) need up to 68s gas save on 3..5 geysers
       (* 68.0 neural-research-mult)] ; governor-param: 68.0s T1-core high-gas research escrow horizon scaled by neural research drive
      [(memq tier '(T1-core T2-macro))
       (* MACRO-CORE-RESERVE-HORIZON neural-core-mult)]
      [else 0.0]))
  (define slot (ledger-request-producer-slot req))
  (define open-cnt (ledger-open-slot-count ledger slot))
  (define s-wait (slot-busy-wait-sec ledger slot))
  (define stale-unbound-slot?
    (let ([st-ht (hash-ref *ledger-stale-slots-table* ledger #f)])
      (and (hash? st-ht) (hash-ref st-ht slot #f))))
  (define abundant-bank-busy-slot?
    (and (= open-cnt 0)
         (not (memq slot '(worker larva)))
         (>= (resource-ledger-avail-min ledger) 600) ; physics: >= 600M covers upgrade + concurrent production without busy-slot escrow
         (>= (resource-ledger-avail-gas ledger) 300))) ; physics: >= 300G covers full upgrade gas + tech production without busy-slot escrow
  ;; If producer slot is nonexistent, stuck on unbound <= 2.0s placeholder > 6s, or bank already covers all queues, do not ghost-reserve
  (define max-busy-wait-sec
    (if (and (eq? tier 'T1-core)
             (eq? akind 'research)
             (>= (ledger-request-gas-cost req) 150)) ; physics: 150..300G +2/+3 upgrades require ~22s gas pre-bank on 3-4 geysers
        (* 22.0 (clamp-fl neural-research-mult 0.85 1.30)) ; physics: 22.0s pre-banks 225G across final 20% of +1/+2 research
        MACRO-BUSY-SLOT-RESERVE-MAX-SEC))
  (define slot-reachable?
    (or (> open-cnt 0)
        (memq slot '(worker larva))
        (and (> s-wait 0.0)
             (<= s-wait max-busy-wait-sec)
             (not stale-unbound-slot?)
             (not abundant-bank-busy-slot?))))
  (define expand-window-ok?
    (or (not is-expand?)
        is-bo-expand?
        (let* ([missing-m (max 0.0 (- (exact->inexact (ledger-request-min-cost req))
                                      (exact->inexact (resource-ledger-avail-min ledger))))]
               [eff-m-rate (max 4.0 (resource-ledger-m-rate-sec ledger))] ; physics: 4.0 M/s harvest floor
               [exp-horizon (if (eq? tier 'T0-survival)
                                MACRO-BO-EXPAND-RESERVE-HORIZON
                                neural-expand-horizon)])
          (<= (/ missing-m eff-m-rate) exp-horizon))))
  (define max-k (max 1 (ledger-request-count req)))
  (define resv-splittable?
    (and (> max-k 1)
         (memq (ledger-request-action-kind req) '(train morph-unit))))
  (define unit-m (quotient (ledger-request-min-cost req) max-k))
  (define unit-g (quotient (ledger-request-gas-cost req) max-k))
  (define unit-s (quotient (ledger-request-supply-cost req) max-k))
  (define already-locked-on-slot
    (if resv-splittable?
        (for/sum ([r (in-list (resource-ledger-reservations ledger))]
                  #:when (and (ledger-reservation-locks-slot? r)
                              (eq? (ledger-request-producer-slot (ledger-reservation-req r)) slot)))
          (* (ledger-request-count (ledger-reservation-req r))
             (slot-units-per-item (ledger-reservation-req r))))
        0))
  ;; Cap multi-unit training/morph escrow to live producer slots (`min(count, max(1, live-slots))`)
  ;; so a 1-Stargate `void-ray 2` step escrows 250M/150G instead of locking 500M/300G (#5188737).
  (define cap-k
    (if resv-splittable?
        (let* ([upi (slot-units-per-item req)]
               [free-open (max 0 (- open-cnt already-locked-on-slot))]
               [live-item-slots (quotient free-open upi)])
          (min max-k (max 1 live-item-slots)))
        max-k))
  (define at-max-sup-cap? (hash-ref *ledger-at-max-supply-cap-table* ledger #f))
  (define (supply-ok-for-k? k)
    (define k-sup (if (= k max-k) (ledger-request-supply-cost req) (* k unit-s)))
    (or (<= k-sup 0)
        (not at-max-sup-cap?)
        (>= (resource-ledger-avail-supply ledger) k-sup)))
  (cond
    [(or (<= h-max 0.0)
         (not slot-reachable?)
         (not expand-window-ok?)
         (refusal-active? (resource-ledger-physical-refusals ledger)
                          id
                          (resource-ledger-frame ledger)))
     #f]
    [else
     (define prev-rs (resource-ledger-reservations ledger))
     (define prev-last (and (pair? prev-rs) (last prev-rs)))
     (define prev-cm (if prev-last (ledger-reservation-cum-min-needed prev-last) 0.0))
     (define prev-cg (if prev-last (ledger-reservation-cum-gas-needed prev-last) 0.0))
     (define prev-eta (if prev-last (ledger-reservation-eta-fund-sec prev-last) 0.0))
     (define min-k (if resv-splittable? 1 cap-k))
     (let loop ([k cap-k])
       (cond
         [(< k min-k) #f]
         [(not (supply-ok-for-k? k)) (loop (sub1 k))]
         [else
          (define req-m (if (= k max-k) (ledger-request-min-cost req) (* k unit-m)))
          (define req-g (if (= k max-k) (ledger-request-gas-cost req) (* k unit-g)))
          (define req-s (if (= k max-k) (ledger-request-supply-cost req) (* k unit-s)))
          (define cm (+ prev-cm (exact->inexact req-m)))
          (define cg (+ prev-cg (exact->inexact req-g)))
          (define wm (resource-wait-sec cm (resource-ledger-avail-min ledger) (resource-ledger-m-rate-sec ledger)))
          (define wg (resource-wait-sec cg (resource-ledger-avail-gas ledger) (resource-ledger-g-rate-sec ledger)))
          (define eta (max prev-eta wm wg s-wait))
          (cond
            [(<= eta h-max)
             (define eff-req
               (if (= k max-k)
                   req
                   (ledger-request id
                                   (ledger-request-controller req)
                                   tier
                                   (ledger-request-action-kind req)
                                   req-m
                                   req-g
                                   req-s
                                   slot
                                   (ledger-request-slot-duration-sec req)
                                   k
                                   (ledger-request-hint-xy req)
                                   (ledger-request-reason req))))
             (define locks? (not (eq? slot 'worker)))
             (define res (ledger-reservation eff-req cm cg eta locks?))
             (set-resource-ledger-reservations! ledger (append prev-rs (list res)))
             res]
            [else (loop (sub1 k))])]))]))

(define (ledger-committed-requests ledger)
  (reverse (resource-ledger-committed-orders ledger)))

;; Weighted per-facility steady-state drain `(values m-sec g-sec)` for a producer family.
(define (facility-family-drain-per-instance family comp-mix)
  (define default-rates
    (case family
      [(barracks-reactor)  (cons 5.55 0.0)]  ; physics: 2 Marines / 18s = 100M / 18s
      [(barracks-techlab)  (cons 4.76 1.19)] ; physics: 1 Marauder / 21s = 100M, 25G / 21s
      [(barracks-naked)    (cons 2.78 0.0)]  ; physics: 1 Marine / 18s = 50M / 18s
      [(factory-reactor)   (cons 9.30 1.15)] ; physics: 2 Hellion/Mine / ~21s
      [(factory-techlab)   (cons 4.69 3.91)] ; physics: 1 Siege Tank / 32s = 150M, 125G / 32s
      [(factory-naked)     (cons 3.72 0.60)] ; physics: 1 Hellion/Mine / ~21s
      [(starport-reactor)  (cons 7.35 5.50)] ; physics: 2 Medivac/Viking / 30s
      [(starport-techlab)  (cons 3.95 3.60)] ; physics: Raven/Banshee/BC cycle
      [(starport-naked)    (cons 4.00 3.00)] ; physics: 1 Medivac/Viking / 30s
      [(gateway)           (cons 4.20 1.60)] ; physics: Zealot/Stalker/Adept / ~26s
      [(robotics-facility) (cons 6.20 3.80)] ; physics: Immortal/Colossus/Disruptor / ~42s
      [(stargate)          (cons 5.60 4.10)] ; physics: VoidRay/Tempest/Carrier/Oracle / ~43s
      [(hatchery)          (cons 5.20 2.10)] ; physics: natural + injected Larva combat spend
      [else                (cons 0.0  0.0)]))
  (if (or (not (hash? comp-mix)) (= (hash-count comp-mix) 0))
      (values (car default-rates) (cdr default-rates))
      (let* ([family-base
              (case family
                [(barracks-reactor barracks-techlab barracks-naked) 'barracks]
                [(factory-reactor factory-techlab factory-naked)    'factory]
                [(starport-reactor starport-techlab starport-naked) 'starport]
                [(hatchery) 'larva]
                [else family])]
             [reactor-mult (cond
                             [(memq family '(barracks-reactor factory-reactor starport-reactor)) 2.0] ; physics: 2 concurrent Reactor queues
                             [(eq? family 'hatchery) 1.15] ; physics: ~1.15 net combat Larva share per Hatchery (rest Drones/Overlords)
                             [else 1.0])])
        (define-values (w-sum m-sum g-sum)
          (for/fold ([ws 0.0] [ms 0.0] [gs 0.0]) ([(u w) (in-hash comp-mix)])
            (define node (lookup-sc2-tech-node u))
            (define wt (if (real? w) (max 0.0 (exact->inexact w)) 0.0))
            (if (and node (> wt 0.0)
                     (or (eq? (sc2-tech-node-producer-slot node) family-base)
                         (and (eq? family-base 'larva)
                              (memq (sc2-tech-node-kind node) '(train morph))
                              (eq? (sc2-tech-node-race node) 'Zerg))))
                (let* ([dur (max 8.0 (/ (exact->inexact (sc2-tech-node-build-frames node)) SC2-FASTER-FPS))]
                       [tl-req? (memq (string->symbol (string-append (symbol->string family-base) "-techlab"))
                                      (sc2-tech-node-prereqs node))]
                       [matches-sub?
                        (cond
                          [(memq family '(barracks-reactor barracks-naked factory-reactor factory-naked starport-reactor starport-naked))
                           (not tl-req?)]
                          [(memq family '(barracks-techlab factory-techlab starport-techlab)) #t]
                          [else #t])])
                  (if matches-sub?
                      (values (+ ws wt)
                              (+ ms (* wt reactor-mult (/ (exact->inexact (sc2-tech-node-min-cost node)) dur)))
                              (+ gs (* wt reactor-mult (/ (exact->inexact (sc2-tech-node-gas-cost node)) dur))))
                      (values ws ms gs)))
                (values ws ms gs))))
        (if (> w-sum 1e-6)
            (values (/ m-sum w-sum) (/ g-sum w-sum))
            ;; Facility family has 0 weight in non-empty `comp-mix` (e.g., idle opening Stargate) -> 0 steady drain!
            (values 0.0 0.0)))))

(define GAS-PAYOFF-TECH-SYMS
  '(lair hive roach-warren baneling-nest hydralisk-den lurker-den infestation-pit spire greater-spire ultralisk-cavern
    barracks-techlab factory factory-techlab starport starport-techlab armory ghost-academy fusion-core
    cybernetics-core twilight-council robotics-facility robotics-bay stargate fleet-beacon templar-archive dark-shrine))

;; Computes `flow-stoichiometry-report`:
;; Law A -- Raw-Income & Neural-Aligned Stoichiometry Separation:
;;   - `G*` is computed from steady-state facility gas drain + `<= 25s`-ETA forward tech
;;     + neural `(g_army, g_tech, g_upgrades)` gas demand + active gas reservations (`R_g`)
;;     across active non-depleted geysers, excluding lump-sum mineral saves (`res-min-tot`).
;;   - Enforces continuous Vespene harvest floor (`min(6, 3 * active_geysers)` at `>= 20` workers,
;;     `min(3, 3 * active_geysers)` at `16..19` workers, yield-adjusted on Rich Vespene) whenever
;;     `gas_bank < 550G` and `active_gas_pull_count == 0`, subject to the mineral
;;     backbone and the funded home-defense check below.
(define (compute-flow-stoichiometry ledger input
                                    #:comp-mix [comp-mix (hasheq)]
                                    #:active-gas-pull-count [active-gas-pull-count 0]
                                    #:rich-geysers [rich-geysers 0]
                                    #:bo-saturate-geysers? [bo-saturate-geysers? #f]
                                    #:posture [posture #f]
                                    #:goals [goals #f]
                                    #:hysteresis-key [hysteresis-key #f])
  (define frame (macro-step-input-frame input))
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define mw (max 0 (macro-step-input-mineral-harvesters input)))
  (define gw (max 0 (macro-step-input-gas-harvesters input)))
  (define w-alive (+ mw gw))
  (define r-bases (max 1 (ready-bases-for-race race rdy)))
  (define-values (r-geysers _pend-geysers _occ-vents r-rich)
    (mining-geyser-counts input rich-geysers))

  (define (default-half-eta sym fallback-sec)
    (define nd (lookup-sc2-tech-node sym))
    (if nd
        (* 0.5 (/ (exact->inexact (sc2-tech-node-build-frames nd)) SC2-FASTER-FPS)) ; physics: 50% build time fallback
        fallback-sec))

  (define (eff-fac-cnt sym)
    (define rc (count-equivalent-structures rdy sym))
    (define tc (count-equivalent-structures tot sym))
    (define pend (max 0 (- tc rc)))
    (define eta (ht-fl etas sym (default-half-eta sym 20.0)))
    (+ (exact->inexact rc)
       (if (and (> pend 0) (<= eta MACRO-FWD-TECH-WINDOW-SEC))
           (* MACRO-COMPLETING-FAC-WEIGHT (exact->inexact pend))
           0.0)))

  ;; 1. Steady-state combat facility drain
  (define-values (m-fac-sec g-fac-sec)
    (case race
      [(Terran)
       (define n-rax (eff-fac-cnt 'barracks))
       (define n-rtl (min n-rax (eff-fac-cnt 'barracks-techlab)))
       (define n-rrx (min (max 0.0 (- n-rax n-rtl)) (eff-fac-cnt 'barracks-reactor)))
       (define n-rnk (max 0.0 (- n-rax n-rtl n-rrx)))
       (define n-fac (eff-fac-cnt 'factory))
       (define n-ftl (min n-fac (eff-fac-cnt 'factory-techlab)))
       (define n-frx (min (max 0.0 (- n-fac n-ftl)) (eff-fac-cnt 'factory-reactor)))
       (define n-fnk (max 0.0 (- n-fac n-ftl n-frx)))
       (define n-sp  (eff-fac-cnt 'starport))
       (define n-stl (min n-sp (eff-fac-cnt 'starport-techlab)))
       (define n-srx (min (max 0.0 (- n-sp n-stl)) (eff-fac-cnt 'starport-reactor)))
       (define n-snk (max 0.0 (- n-sp n-stl n-srx)))
       (define pairs
         (list (cons 'barracks-techlab n-rtl) (cons 'barracks-reactor n-rrx) (cons 'barracks-naked n-rnk)
               (cons 'factory-techlab n-ftl)  (cons 'factory-reactor n-frx)  (cons 'factory-naked n-fnk)
               (cons 'starport-techlab n-stl) (cons 'starport-reactor n-srx) (cons 'starport-naked n-snk)))
       (for/fold ([ms 0.0] [gs 0.0]) ([p (in-list pairs)] #:when (> (cdr p) 0.0))
         (define-values (dm dg) (facility-family-drain-per-instance (car p) comp-mix))
         (values (+ ms (* (cdr p) dm)) (+ gs (* (cdr p) dg))))]
      [(Protoss)
       (define pairs
         (list (cons 'gateway (eff-fac-cnt 'gateway))
               (cons 'robotics-facility (eff-fac-cnt 'robotics-facility))
               (cons 'stargate (eff-fac-cnt 'stargate))))
       (for/fold ([ms 0.0] [gs 0.0]) ([p (in-list pairs)] #:when (> (cdr p) 0.0))
         (define-values (dm dg) (facility-family-drain-per-instance (car p) comp-mix))
         (values (+ ms (* (cdr p) dm)) (+ gs (* (cdr p) dg))))]
      [else
       (define n-h (eff-fac-cnt 'hatchery))
       (define-values (dm dg) (facility-family-drain-per-instance 'hatchery comp-mix))
       (values (* n-h dm) (* n-h dg))]))

  ;; 2. Physical base worker saturation drain (for diagnostic `mineral-demand-rate` only; never touches G*!)
  (define phys-min-deficit
    (max 0 (- (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE r-bases) w-alive)))
  (define m-worker-sec
    (* (/ 50.0 12.0) ; physics: 50M / 12s SCV/Probe/Drone base cycle
       (min (exact->inexact r-bases)
            (/ (exact->inexact phys-min-deficit) 2.5))))

  ;; 3. Forward tech gas rate for in-progress gas-unlocking structures completing within <= 25s
  (define fwd-tech-gas-sec
    (for/fold ([acc 0.0]) ([tsym (in-list GAS-PAYOFF-TECH-SYMS)])
      (define rc (count-equivalent-structures rdy tsym))
      (define tc (count-equivalent-structures tot tsym))
      (define eta (ht-fl etas tsym (default-half-eta tsym 22.0)))
      (if (and (> tc rc) (<= eta MACRO-FWD-TECH-WINDOW-SEC))
          (+ acc 3.2) ; physics: ~3.2 G/sec payoff unit/upgrade burn once tech completes
          acc)))

  ;; 4. Active reservations (`res-min-tot` recorded for telemetry ONLY; strictly excluded from `G*`!)
  (define rs (resource-ledger-reservations ledger))
  (define res-last (and (pair? rs) (last rs)))
  (define res-min-tot
    (if res-last (inexact->exact (round (ledger-reservation-cum-min-needed res-last))) 0))
  (define res-gas-tot
    (if res-last (inexact->exact (round (ledger-reservation-cum-gas-needed res-last))) 0))

  ;; Initial step Vespene bank (strictly decoupled from mineral bank `m0`)
  (define g0 (exact->inexact (max 0 (macro-step-input-gas input))))

  ;; Continuous neural gas drive from `goal-flow-simplex` (`w_tech_infra + w_tech_upgrades`),
  ;; `(g_army, g_tech, g_upgrades)`, and analytical shadow prices `nabla Phi_theta` (`'gas-bank`, `'tech`)
  ;; across ALL compositions (not only 0-gas openings!), bounded by physical Vespene & mineral backbone floors.
  (define ledger-ndir (ledger-neural-directive ledger))
  (define eff-ndir
    (cond
      [(and (goal-activations? goals)
            (or (not (goal-directive? ledger-ndir))
                (not (eq? (goal-directive-activations ledger-ndir) goals))))
       (evaluate-canonical-goal-directive
        goals
        #:features (and (goal-directive? ledger-ndir) (goal-directive-features ledger-ndir)))]
      [(goal-directive? ledger-ndir) ledger-ndir]
      [(goal-activations? goals) (evaluate-canonical-goal-directive goals)]
      [else #f]))
  (define eff-goals
    (cond
      [(goal-activations? goals) goals]
      [(goal-directive? eff-ndir) (goal-directive-activations eff-ndir)]
      [else #f]))
  (define g-army-act
    (if (goal-activations? eff-goals) (goal-activations-army eff-goals) 0.50)) ; governor-param: neutral 0.50 army activation
  (define g-tech-act
    (if (goal-activations? eff-goals) (goal-activations-tech eff-goals) 0.45)) ; governor-param: neutral 0.45 tech activation
  (define g-upg-act
    (if (goal-activations? eff-goals) (goal-activations-upgrades eff-goals) 0.45)) ; governor-param: neutral 0.45 upgrade activation
  (define fsim-stoich
    (and (goal-directive? eff-ndir) (goal-directive-flow-simplex eff-ndir)))
  (define w-tech-gas-share
    (if (and (flvector? fsim-stoich) (>= (flvector-length fsim-stoich) 6))
        (+ (flvector-ref fsim-stoich 4) (flvector-ref fsim-stoich 5))
        0.30)) ; governor-param: neutral 0.30 combined tech-infra + tech-upgrades simplex share
  (define sp-stoich
    (and (goal-directive? eff-ndir) (goal-directive-shadow-prices eff-ndir)))
  (define shadow-gas-boost
    (if (hash? sp-stoich)
        (clamp-fl (* 1.60 (+ (exact->inexact (hash-ref sp-stoich 'gas-bank 0.0))
                             (* 0.75 (exact->inexact (hash-ref sp-stoich 'tech 0.0)))))
                  -0.35 0.55) ; governor-param: bounded shadow-price Vespene demand modulation
        0.0))
  (define raw-head-gas-drive
    (+ (* 0.25 g-army-act) (* 0.40 g-tech-act) (* 0.35 g-upg-act))) ; governor-param: convex head Vespene drive
  (define neural-gas-drive
    (if eff-ndir
        (clamp-fl (+ (* 0.55 raw-head-gas-drive)
                     (* 0.85 w-tech-gas-share)
                     shadow-gas-boost)
                  0.15 1.45) ; governor-param: continuous simplex + shadow-price Vespene demand multiplier
        (clamp-fl (+ (* 0.45 g-army-act) (* 0.30 g-tech-act) (* 0.25 g-upg-act)) 0.35 1.0))) ; governor-param: fallback convex neural gas drive

  (define max-gas-slots (* SC2-IDEAL-WORKERS-PER-GEYSER r-geysers))
  (define m0 (max 0 (macro-step-input-minerals input)))
  (define avail-g-post (exact->inexact (max 0 (resource-ledger-avail-gas ledger))))
  (define late-t3-gas-tech-active?
    (and (>= r-bases 4) ; pro-data: >= 4 ready bases with T3 gas sinks sustains >= 4 geysers (12 workers)
         (or (>= m0 350) (< g0 MACRO-GAS-TAPER-FLOOR)) ; physics: yield gas lock to minerals when < 350M and already floating >= 450G
         (> (+ (count-equivalent-structures tot 'templar-archive)
               (count-equivalent-structures tot 'fleet-beacon)
               (count-equivalent-structures tot 'robotics-bay)
               (if (>= m0 600) (count-equivalent-structures tot 'hive) 0) ; physics: >= 600M mineral bank required before locking 12 gas Drones on Hive
               (count-equivalent-structures tot 'starport-techlab))
            0)))
  (define eff-g-bank
    (if late-t3-gas-tech-active? avail-g-post g0))
  (define eff-gas-taper-floor
    (cond
      [late-t3-gas-tech-active?
       600.0] ; physics: >= 600G post-commit Vespene bank required before tapering 4+ base T3 gas
      [(and (not (memq posture '(defend-rush anti-turtle)))
            (< w-alive 50)) ; pro-data: pre-50w macro/timing tapers gas above 400G to preserve mineral velocity
       400.0] ; physics: > 400G pre-saturation opening surplus shifts workers toward mineral production
      [else
       MACRO-GAS-TAPER-FLOOR]))
  (define eff-gas-taper-span
    (cond
      [late-t3-gas-tech-active? 600.0] ; governor-param: 600..1200G smooth late-game T3 Vespene taper span
      [(<= eff-gas-taper-floor 400.0) 400.0] ; governor-param: 400..800G pre-saturation smooth taper span
      [else MACRO-GAS-TAPER-SPAN]))
  (define opening-bo-gas-pull-zero-ok?
    (and (< frame 4032) ; pro-data: < 3:00 (4032f) opening Metabolic Boost / Fast-Factory CC gas-pull window
         (< w-alive 19) ; pro-data: < 19 workers during < 3:00 opening mineral-for-CC/3rd ramp
         (> active-gas-pull-count 0))) ; physics: explicit opening BO #:pull-off-gas directive only
  (define severe-min-starvation-emergency?
    (and (< m0 75)     ; physics: < 75M severe mineral-starvation emergency threshold
         (>= g0 600.0) ; physics: >= 600G high vespene bank during mineral emergency
         (< mw 8)))    ; physics: < 8 mineral harvesters emergency floor
  (define allow-zero-gas-floor?
    (or (<= r-geysers 0)
        (<= w-alive 0)
        opening-bo-gas-pull-zero-ok?
        severe-min-starvation-emergency?))
  (define std-active-floor-workers
    (cond
      [allow-zero-gas-floor?
       0]
      [(> active-gas-pull-count 0)
       (max 1 (min max-gas-slots (- max-gas-slots active-gas-pull-count)))] ; physics: keep >=1 harvester on safe geyser outside Zerg <19w/<3:00 speed pull
      [(and late-t3-gas-tech-active? (< avail-g-post 600.0)) ; physics: < 600G avail Vespene on 4+ bases with T3 tech locks >= 12 gas workers
       (min 12 max-gas-slots)] ; pro-data: >= 4 saturated geysers (12 workers) feeds HT/Archon/Tempest/Colossus/Viper/BC
      [(>= eff-g-bank eff-gas-taper-floor)
       (if (and late-t3-gas-tech-active? (< avail-g-post 1200.0)) ; pro-data: < 1200G 4+ base T3 keeps >= 2 geysers active
           (min 6 max-gas-slots) ; physics: 2 saturated geysers (6 workers) mid-taper floor on 4+ bases
           (min 3 max-gas-slots))] ; physics: keep >=1 saturated geyser (<=3 workers) during high-gas taper without whipsawing to 0
      [(and (>= w-alive 20)
            (or (eq? posture 'defend-rush)
                (>= w-alive 50) ; pro-data: >= 50w 3-base saturation sustains >= 6 gas workers continuously
                (< g0 90.0))) ; physics: < 90G low-bank recovery sustains 2 saturated geysers at >= 20w
       (min 6 max-gas-slots)] ; physics: 2 saturated geysers (6 workers) continuous combat/tech gas floor
      [(>= w-alive 11) ; pro-data: >= 11 live workers sustains >= 1 saturated geyser (8 mineral + 3 gas)
       (min 3 max-gas-slots)] ; physics: 1 saturated geyser (3 workers) baseline gas floor
      [else
       (min (max 1 (- w-alive 6)) (min 3 max-gas-slots))])) ; physics: >=1 active gas harvester on non-depleted geyser

  (define comp-uses-gas?
    (and (hash? comp-mix)
         (for/or ([(u w) (in-hash comp-mix)])
           (define n (lookup-sc2-tech-node u))
           (and (real? w) (> w 0.05) n (> (sc2-tech-node-gas-cost n) 0)))))
  (define continuous-floor-gas-sec
    (if (> std-active-floor-workers 0)
        (* (exact->inexact std-active-floor-workers) MACRO-GAS-RATE-PER-WORKER-SEC)
        0.0))

  ;; Pure Vespene flow demand `R_g` (zero `res-min-tot` coupling, zero `m0 < 100` whipsaw!)
  ;; Modulated across ALL compositions (not only 0-gas!) by `goal-flow-simplex` + `nabla Phi_theta`.
  (define upg-tech-baseline-sec
    (cond
      [(or (< w-alive 22) (<= r-geysers 0)) 0.0] ; pro-data: >= 22w steady tech/upgrade gas flow
      [(not eff-ndir)
       (* 1.50 (exact->inexact (min 2 r-geysers)))] ; physics: ~1.50 G/sec per geyser neutral baseline when goals omitted
      [(or (> g-fac-sec 0.0) comp-uses-gas?)
       (* 1.65 neural-gas-drive (exact->inexact (min 3 r-geysers)))] ; governor-param: neural simplex + shadow-price tech/upgrade Vespene demand across active geysers
      [else
       (* 1.55 neural-gas-drive (exact->inexact (min 3 r-geysers)))])) ; governor-param: neural Vespene pre-bank before gas facilities finish
  (define neural-fac-gas-scale
    (if (and eff-ndir (>= g0 120.0)) ; physics: >= 120G safe Vespene reserve allows neural simplex to shift marginal gas vs mineral harvesters
        (clamp-fl (+ 0.55 (* 0.65 neural-gas-drive)) 0.60 1.25) ; governor-param: 0.60..1.25x centered around neutral 0.70 drive = 1.0x
        1.0))
  (define r-g-base
    (+ (* neural-fac-gas-scale (+ g-fac-sec upg-tech-baseline-sec))
       fwd-tech-gas-sec
       (/ (exact->inexact res-gas-tot) MACRO-FLOW-HORIZON-SEC)))
  (define neural-excess-gas-scale
    (if (and eff-ndir (>= r-geysers 3) (>= g0 90.0)) ; pro-data: >= 3 geysers with >= 90G buffer delegates marginal 3rd..8th geyser harvesters to goal-cortex
        (clamp-fl (* (+ 0.45 (* 0.75 neural-gas-drive)) ; governor-param: simplex + shadow-price drive centered at ~1.0x for 0.73 drive
                     (+ 0.35 (* 1.00 (min g-tech-act g-upg-act)))) ; governor-param: bottleneck tech/upgrade inhibition trims marginal geysers above safety floor
                  0.15 1.25) ; governor-param: bounded 0.15..1.25x marginal Vespene demand above continuous-floor-gas-sec
        1.0))
  (define r-g-raw
    (if (> r-g-base continuous-floor-gas-sec)
        (+ continuous-floor-gas-sec
           (* neural-excess-gas-scale (- r-g-base continuous-floor-gas-sec)))
        continuous-floor-gas-sec))

  ;; Smooth gas-bank taper strictly above `eff-gas-taper-floor + res_gas`
  (define taper-floor (+ eff-gas-taper-floor (exact->inexact res-gas-tot)))
  (define gas-bank-taper
    (if (> eff-g-bank taper-floor)
        (clamp-fl (/ (- (+ taper-floor eff-gas-taper-span) eff-g-bank) eff-gas-taper-span) 0.0 1.0)
        1.0))
  (define r-g-tapered (* r-g-raw gas-bank-taper))

  (define tot-g-denom (max 1 r-geysers r-rich))
  (define rich-mult
    (/ (+ (exact->inexact (- tot-g-denom (min tot-g-denom r-rich)))
          (* MACRO-RICH-GAS-MULTIPLIER (exact->inexact (min tot-g-denom r-rich))))
       (exact->inexact tot-g-denom)))
  (define y-g (* MACRO-GAS-RATE-PER-WORKER-SEC rich-mult))

  ;; Mineral backbone preserves >= 12 workers on 1 base while leaving physical room for `std-active-floor-workers`
  ;; at `w_alive >= 16` even after midgame worker harass across 3-4 bases.
  (define raw-min-backbone
    (max MACRO-MIN-BACKBONE-FLOOR
         (* 8 (min r-bases 4)))) ; physics: 8 mineral workers/base standard backbone
  (define w-min-backbone
    (cond
      [severe-min-starvation-emergency?
       w-alive] ; physics: return all harvesters to minerals under <75M / >=600G / <8mw emergency
      [(>= w-alive 20) ; pro-data: >= 20w guarantees required active gas floor slots remain unblocked
       (define req-open-g (min (max 3 std-active-floor-workers) max-gas-slots))
       (min w-alive
            (min raw-min-backbone
                 (max MACRO-MIN-BACKBONE-FLOOR (- w-alive req-open-g))))] ; physics: >= 12 mineral workers + active gas floor
      [(>= w-alive 16) ; pro-data: 16..19w guarantees up to 3 gas slots remain unblocked
       (min w-alive
            (max MACRO-MIN-BACKBONE-FLOOR (- w-alive (min 3 max-gas-slots))))] ; physics: >= 12 mineral workers + 3 gas slots
      [(and bo-saturate-geysers? (<= active-gas-pull-count 0))
       (min w-alive
            (max 8 (- w-alive (min 3 max-gas-slots))))] ; physics: >= 8 mineral workers + 3/3 opening BO geyser saturation
      [allow-zero-gas-floor?
       (min w-alive MACRO-MIN-BACKBONE-FLOOR)]
      [else
       (min (max 0 (sub1 w-alive)) MACRO-MIN-BACKBONE-FLOOR)])) ; physics: keep 12 mineral workers at 13..15w while preserving >=1 gas slot
  (define pro-gas-slot-cap
    (if bo-saturate-geysers?
        max-gas-slots
        (min max-gas-slots 24))) ; pro-data: 24-worker (8-geyser) late-game Vespene saturation ceiling
  ;; The home defense cannot staff both a full mineral line and one
  ;; geyser. Keep one gas miner if the remaining bank covers reservations
  ;; and the next production window. Include tech about to finish even if
  ;; its units are absent from the current composition.
  (define funded-defense?
    (and (ledger-crisis-preempt? ledger)
         (zero? active-gas-pull-count)
         (< w-alive (+ SC2-IDEAL-WORKERS-PER-MINERAL-LINE SC2-IDEAL-WORKERS-PER-GEYSER))
         (< (resource-ledger-avail-min ledger)
            (* MACRO-FLOW-HORIZON-SEC (+ m-fac-sec m-worker-sec)))
         (>= (- avail-g-post res-gas-tot)
             (max MACRO-GAS-STAFFING-BANK
                  (* MACRO-FLOW-HORIZON-SEC (+ g-fac-sec fwd-tech-gas-sec upg-tech-baseline-sec))))))
  (define available-for-gas (min pro-gas-slot-cap (max 0 (- w-alive w-min-backbone))))
  (define max-allowed-g
    (if funded-defense? (min 1 available-for-gas) available-for-gas)) ; physics: keep one gas miner if possible
  ;; Idle production capacity can make even tapered demand exceed every
  ;; geyser's combined yield. Credit surplus gas against reachable income
  ;; in proportion to the facility cycles our minerals cannot fund.
  (define funded-share
    (if (positive? m-fac-sec)
        (min 1.0 (/ (+ (resource-ledger-m-rate-sec ledger)
                       (/ m0 MACRO-FLOW-HORIZON-SEC))
                    m-fac-sec))
        1.0))
  ;; The buffer can fund pending orders. Protect the larger amount and
  ;; exclude purchases already made this step.
  (define surplus-gas (max 0.0 (- avail-g-post (max eff-gas-taper-floor res-gas-tot))))
  (define harvest-gas-sec
    (min r-g-tapered
         (max 0.0 (- (* max-allowed-g y-g)
                     (/ (* surplus-gas (- 1.0 funded-share)) MACRO-FLOW-HORIZON-SEC)))))
  (define g-floor
    (if (> std-active-floor-workers 0)
        (min max-allowed-g
             (inexact->exact (ceiling (/ (exact->inexact std-active-floor-workers) rich-mult))))
        0))
  (define g-star-raw
    (cond
      [(<= max-allowed-g 0) 0]
      [(and bo-saturate-geysers? (<= g0 taper-floor))
       max-allowed-g] ; physics: saturate BO-constructed geysers unless #:pull-off-gas or > 550G surplus
      [(<= harvest-gas-sec 1e-6) g-floor]
      [else
       (define raw-gw (inexact->exact (round (/ harvest-gas-sec (max 0.10 y-g)))))
       (max g-floor (min max-allowed-g raw-gw))]))

  (define g-star-target
    (max g-floor (- (min max-allowed-g g-star-raw) (max 0 active-gas-pull-count))))

  ;; +/-1 worker hysteresis deadband with 3.0s (67f) hold when `hysteresis-key` is supplied
  (define g-star
    (if (not hysteresis-key)
        g-star-target
        (let ([rec (hash-ref *stoich-hysteresis-table* hysteresis-key #f)])
          (cond
            [(not (vector? rec))
             (hash-set! *stoich-hysteresis-table*
                        hysteresis-key
                        (vector g-star-target frame active-gas-pull-count r-geysers))
             g-star-target]
            [else
             (define prev-g (vector-ref rec 0))
             (define last-f (vector-ref rec 1))
             (define prev-pull (vector-ref rec 2))
             (define prev-rg (vector-ref rec 3))
             (define clamped-prev (max g-floor (min max-allowed-g prev-g)))
             (define structural-shift?
               (or (not (= active-gas-pull-count prev-pull))
                   (not (= r-geysers prev-rg))
                   (> prev-g max-allowed-g)
                   (< prev-g g-floor)))
             (define hold-expired?
               (or (< frame last-f)
                   (>= (- frame last-f) MACRO-GSTAR-HOLD-FRAMES)))
             (define zero-boundary-cross?
               (or (and (= g-star-target 0) (> clamped-prev 0))
                   (and (> g-star-target 0) (= clamped-prev 0))))
             (define exceeds-deadband?
               (or (> (abs (- g-star-target clamped-prev)) 1)
                   zero-boundary-cross?))
             (if (or structural-shift? (and hold-expired? exceeds-deadband?))
                 (begin
                   (hash-set! *stoich-hysteresis-table*
                              hysteresis-key
                              (vector g-star-target frame active-gas-pull-count r-geysers))
                   g-star-target)
                 clamped-prev)]))))

  (define m-demand-per-min (* 60.0 (+ m-fac-sec m-worker-sec)))
  (define g-demand-per-min (* 60.0 (max (+ g-fac-sec fwd-tech-gas-sec)
                                        (/ (exact->inexact res-gas-tot) MACRO-FLOW-HORIZON-SEC)
                                        r-g-tapered)))

  (flow-stoichiometry-report
   (resource-ledger-m-rate-sec ledger)
   (resource-ledger-g-rate-sec ledger)
   m-fac-sec
   g-fac-sec
   res-min-tot
   res-gas-tot
   fwd-tech-gas-sec
   m-demand-per-min
   g-demand-per-min
   g-star))
