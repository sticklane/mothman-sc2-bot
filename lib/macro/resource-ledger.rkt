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

(require racket/list
         racket/math
         "../sc2-game-constants.rkt"
         "macro-types.rkt"
         "tech-dag.rkt")

(provide (struct-out resource-ledger)
         MACRO-MINERAL-RATE-PER-WORKER-SEC
         MACRO-GAS-RATE-PER-WORKER-SEC
         MACRO-MULE-MINERAL-RATE-SEC
         MACRO-ANTI-ZENO-LOCK-SEC
         MACRO-FLOW-HORIZON-SEC
         compute-live-income-rates
         refusal-active?
         make-resource-ledger
         ledger-open-slot-count
         slot-has-active-reservation?
         resolve-producer-slot-for-node
         ledger-can-commit-without-delay?
         ledger-try-commit!
         ledger-reserve!
         ledger-committed-requests
         recompute-reservations-etas
         compute-flow-stoichiometry)

(define MACRO-MINERAL-RATE-PER-WORKER-SEC (/ 58.0 60.0)) ; physics: 58 M/min standard LotV close/far average
(define MACRO-OVERSAT-MINERAL-FACTOR      0.35)          ; physics: 3rd worker per patch yields ~35% marginal M/sec
(define MACRO-GAS-RATE-PER-WORKER-SEC     (/ 54.0 60.0)) ; physics: 54 G/min per standard Vespene worker
(define MACRO-RICH-GAS-MULTIPLIER         2.0)           ; physics: Rich Vespene geyser yields 2x gas per trip
(define MACRO-MULE-MINERAL-RATE-SEC       (/ 210.0 60.0)); physics: 210 M/min per active Orbital MULE
(define MACRO-ANTI-ZENO-LOCK-SEC          2.0)           ; governor-param: 2.0s single-trip harvest variance lock
(define MACRO-SURVIVAL-RESERVE-HORIZON    60.0)          ; governor-param: max 60s escrow horizon for T0/expansions
(define MACRO-CORE-RESERVE-HORIZON        32.0)          ; governor-param: max 32s escrow horizon for T1/T2 items
(define MACRO-BUSY-SLOT-RESERVE-MAX-SEC   12.0)          ; governor-param: max busy-slot wait eligible for reservation
(define MACRO-FLOW-HORIZON-SEC            30.0)          ; governor-param: 30s steady-state stoichiometry window
(define MACRO-FWD-TECH-WINDOW-SEC         25.0)          ; physics: 25s lead window to pre-fill gas before tech finishes
(define MACRO-COMPLETING-FAC-WEIGHT       0.65)          ; governor-param: 0.65x drain weight on completing facilities
(define MACRO-MIN-STARVED-CUTOFF          100.0)         ; physics: < 100M bank marks acute mineral starvation
(define MACRO-GAS-SURPLUS-FLOOR           162.0)         ; pro-data: > 162G surplus gas bank permits dampening
(define MACRO-GAS-SURPLUS-ABOVE-RES       100.0)         ; governor-param: +100G cushion above reserved gas before dampening
(define MACRO-MIN-MINERAL-BACKBONE        6)             ; physics: keep >= 6 workers on minerals when non-depleted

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
    (define cur (ht-int slots tl-r 0))
    (hash-set! slots tl-r (max 0 (- cur (hash-ref busy-bays tl-r 0)))))
  (for ([bay (in-list '(spawning-pool roach-warren baneling-nest evolution-chamber
                        hydralisk-den lurker-den infestation-pit spire ultralisk-cavern
                        engineering-bay armory ghost-academy fusion-core
                        forge cybernetics-core twilight-council robotics-bay
                        fleet-beacon templar-archive dark-shrine))])
    (define rdy-cnt (count-equivalent-structures rdy bay))
    (define busy-cnt (hash-ref busy-bays bay 0))
    (ensure-slot! bay (max 0 (- rdy-cnt busy-cnt))))

  ;; Morph parent unit pools
  (for ([u (in-list '(roach zergling hydralisk corruptor overlord high-templar))])
    (ensure-slot! u (count-equivalent-units units u)))

  slots)

(define (make-resource-ledger input
                              #:active-mules [active-mules 0]
                              #:rich-geysers [rich-geysers 0])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define mules (max active-mules (ht-int units 'mule)))
  (define r-bases (max 1 (ready-bases-for-race race rdy)))
  (define r-geysers (ready-geysers-for-race race rdy))
  (define r-rich
    (max rich-geysers
         (+ (ht-int rdy 'extractor-rich)
            (ht-int rdy 'assimilator-rich)
            (ht-int rdy 'refinery-rich))))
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
  (resource-ledger
   (macro-step-input-frame input)
   race
   (max 0 (macro-step-input-minerals input))
   (max 0 (macro-step-input-gas input))
   sup-free
   m-rate
   g-rate
   (build-disjoint-open-slots input)
   (if (hash? (macro-step-input-slot-next-free-sec input))
       (macro-step-input-slot-next-free-sec input)
       (hasheq))
   (macro-step-input-physical-refusals input)
   '()
   '()))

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

;; Computes remaining open count on `target-slot` if `req` commits `commit-cnt` items on `slot-b`,
;; modeling Terran/Zerg TownHall sub-pools (`'townhall-any` draws non-bare TownHalls first!).
(define (remaining-slots-after-commit slots slot-b used-b target-slot)
  (define cur-target (ht-int slots target-slot 0))
  (cond
    [(eq? slot-b target-slot)
     (- cur-target used-b)]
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

  (and (not (refusal-active? (resource-ledger-physical-refusals ledger)
                             (ledger-request-id req)
                             (resource-ledger-frame ledger)))
       (<= mb avail-m)
       (<= gb avail-g)
       (or (= sb 0) (<= sb avail-s))
       (<= used-slots (ht-int slots slot-b 0))
       (let ([m-after (exact->inexact (- avail-m mb))]
             [g-after (exact->inexact (- avail-g gb))]
             [locked-per-slot (make-hasheq)])
         (for/and ([r (in-list (resource-ledger-reservations ledger))])
           (define r-req (ledger-reservation-req r))
           (define r-slot (ledger-request-producer-slot r-req))
           (define r-used (* (ledger-request-count r-req) (slot-units-per-item r-req)))
           (define tau-j (ledger-reservation-eta-fund-sec r))
           (when (ledger-reservation-locks-slot? r)
             (hash-set! locked-per-slot r-slot (+ r-used (hash-ref locked-per-slot r-slot 0))))

           ;; T0-survival emergency actions may preempt lower-tier reservations
           (cond
             [(and (eq? tier-b 'T0-survival)
                   (not (eq? (ledger-request-tier r-req) 'T0-survival)))
              #t]
             [else
              ;; 1. Slot Duration Non-Interference (`worker` slot has db = 0.0 and abundance)
              (define rem-on-rslot (remaining-slots-after-commit slots slot-b used-slots r-slot))
              (define cur-on-rslot (ht-int slots r-slot 0))
              (define touches-rslot? (< rem-on-rslot cur-on-rslot))
              (define needed-locks (hash-ref locked-per-slot r-slot 0))
              (define slot-ok?
                (or (not touches-rslot?)
                    (eq? r-slot 'worker)
                    (>= rem-on-rslot needed-locks)
                    (<= db (+ tau-j 1e-9))))

              ;; 2. Zero-Delay Resource Slack (`eta_after <= eta_before`)
              (define cm (ledger-reservation-cum-min-needed r))
              (define cg (ledger-reservation-cum-gas-needed r))
              (define min-ok?
                (cond
                  [(or (= mb 0) (<= cm 0.0)) #t]
                  [(<= tau-j MACRO-ANTI-ZENO-LOCK-SEC)
                   (>= (+ m-after 1e-9) cm)]
                  [(<= m-rate 1e-9)
                   (>= (+ m-after 1e-9) cm)]
                  [else
                   (>= (+ m-after (* m-rate tau-j) 1e-6) cm)]))
              (define gas-ok?
                (cond
                  [(or (= gb 0) (<= cg 0.0)) #t]
                  [(<= tau-j MACRO-ANTI-ZENO-LOCK-SEC)
                   (>= (+ g-after 1e-9) cg)]
                  [(<= g-rate 1e-9)
                   (>= (+ g-after 1e-9) cg)]
                  [else
                   (>= (+ g-after (* g-rate tau-j) 1e-6) cg)]))
              (and slot-ok? min-ok? gas-ok?)])))))

(define (ledger-can-commit-without-delay? ledger req)
  (can-commit-batch-without-delay? ledger req (max 1 (ledger-request-count req))))

(define (decrement-coupled-slots! slots slot-b used-b)
  (define cur (ht-int slots slot-b 0))
  (hash-set! slots slot-b (max 0 (- cur used-b)))
  (cond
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

;; Attempts to commit `req` (trimming multi-unit batch size `count..1` when `action-kind`
;; is batch-splittable). Deducts resources/supply/slots, updates reservation ETAs, and
;; returns the committed `ledger-request` (or `#f` if even 1 item cannot commit).
(define (ledger-try-commit! ledger req)
  (define max-k (max 1 (ledger-request-count req)))
  (define splittable?
    (and (> max-k 1)
         (memq (ledger-request-action-kind req) '(train morph-unit))))
  (define chosen-k
    (if splittable?
        (let loop ([k max-k])
          (cond
            [(<= k 0) 0]
            [(can-commit-batch-without-delay? ledger req k) k]
            [else (loop (sub1 k))]))
        (if (can-commit-batch-without-delay? ledger req max-k) max-k 0)))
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

;; Places a time-horizon reservation when `req` is fundable within its tier horizon `H_max`.
(define (ledger-reserve! ledger req)
  (define id (ledger-request-id req))
  (define tier (ledger-request-tier req))
  (define h-max
    (cond
      [(or (eq? tier 'T0-survival)
           (eq? (ledger-request-action-kind req) 'expand))
       MACRO-SURVIVAL-RESERVE-HORIZON]
      [(memq tier '(T1-core T2-macro))
       MACRO-CORE-RESERVE-HORIZON]
      [else 0.0]))
  (define slot (ledger-request-producer-slot req))
  (define open-cnt (ledger-open-slot-count ledger slot))
  (define s-wait (slot-busy-wait-sec ledger slot))
  ;; If producer slot is nonexistent (0 open AND 0 next-free ETA, except worker/larva), do not ghost-reserve
  (define slot-reachable?
    (or (> open-cnt 0)
        (memq slot '(worker larva))
        (and (> s-wait 0.0) (<= s-wait MACRO-BUSY-SLOT-RESERVE-MAX-SEC))))
  (cond
    [(or (<= h-max 0.0)
         (not slot-reachable?)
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
     (define cm (+ prev-cm (exact->inexact (ledger-request-min-cost req))))
     (define cg (+ prev-cg (exact->inexact (ledger-request-gas-cost req))))
     (define wm (resource-wait-sec cm (resource-ledger-avail-min ledger) (resource-ledger-m-rate-sec ledger)))
     (define wg (resource-wait-sec cg (resource-ledger-avail-gas ledger) (resource-ledger-g-rate-sec ledger)))
     (define eta (max prev-eta wm wg s-wait))
     (cond
       [(<= eta h-max)
        (define locks? (not (eq? slot 'worker)))
        (define res (ledger-reservation req cm cg eta locks?))
        (set-resource-ledger-reservations! ledger (append prev-rs (list res)))
        res]
       [else #f])]))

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
             [reactor-mult (if (memq family '(barracks-reactor factory-reactor starport-reactor)) 2.0 1.0)])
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
            (values (car default-rates) (cdr default-rates))))))

(define GAS-PAYOFF-TECH-SYMS
  '(lair hive roach-warren baneling-nest hydralisk-den lurker-den infestation-pit spire greater-spire ultralisk-cavern
    barracks-techlab factory factory-techlab starport starport-techlab armory ghost-academy fusion-core
    cybernetics-core twilight-council robotics-facility robotics-bay stargate fleet-beacon templar-archive dark-shrine))

;; Computes `flow-stoichiometry-report` (`G*` strictly decoupled from `worker-target-cap`!).
(define (compute-flow-stoichiometry ledger input
                                    #:comp-mix [comp-mix (hasheq)]
                                    #:active-gas-pull-count [active-gas-pull-count 0]
                                    #:rich-geysers [rich-geysers 0]
                                    #:bo-saturate-geysers? [bo-saturate-geysers? #f])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define mw (max 0 (macro-step-input-mineral-harvesters input)))
  (define gw (max 0 (macro-step-input-gas-harvesters input)))
  (define w-alive (+ mw gw))
  (define r-bases (max 1 (ready-bases-for-race race rdy)))
  (define r-geysers (ready-geysers-for-race race rdy))
  (define r-rich
    (max rich-geysers
         (+ (ht-int rdy 'extractor-rich)
            (ht-int rdy 'assimilator-rich)
            (ht-int rdy 'refinery-rich))))

  (define (eff-fac-cnt sym)
    (define rc (count-equivalent-structures rdy sym))
    (define tc (count-equivalent-structures tot sym))
    (define pend (max 0 (- tc rc)))
    (define eta (ht-fl etas sym 15.0))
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

  ;; 2. Physical base worker saturation drain (strictly independent of policy `worker-target`!)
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
      (define eta (ht-fl etas tsym 18.0))
      (if (and (> tc rc) (<= eta MACRO-FWD-TECH-WINDOW-SEC))
          (+ acc 3.2) ; physics: ~3.2 G/sec payoff unit/upgrade burn once tech completes
          acc)))

  ;; 4. Active reservations
  (define rs (resource-ledger-reservations ledger))
  (define res-last (and (pair? rs) (last rs)))
  (define res-min-tot
    (if res-last (inexact->exact (round (ledger-reservation-cum-min-needed res-last))) 0))
  (define res-gas-tot
    (if res-last (inexact->exact (round (ledger-reservation-cum-gas-needed res-last))) 0))

  ;; Use initial step bank so intra-tick commit order never jitters G*
  (define m0 (exact->inexact (max 0 (macro-step-input-minerals input))))
  (define g0 (exact->inexact (max 0 (macro-step-input-gas input))))

  ;; 0-gas recovery floor (`w17-tac-3` invariant): if ready geysers exist and gas < 50 with gas tech/comp,
  ;; maintain positive gas flow demand so workers never stay stuck at 0 on gas.
  (define comp-uses-gas?
    (and (hash? comp-mix)
         (for/or ([(u w) (in-hash comp-mix)])
           (define n (lookup-sc2-tech-node u))
           (and (real? w) (> w 0.05) n (> (sc2-tech-node-gas-cost n) 0)))))
  (define zero-gas-recovery-sec
    (if (and (> r-geysers 0)
             (< g0 50.0) ; physics: < 50G cannot fund any LotV gas unit or tech upgrade
             (or (> g-fac-sec 0.0) (> res-gas-tot 0) (> fwd-tech-gas-sec 0.0) comp-uses-gas?
                 (>= r-geysers 2)))
        (* 2.7 (exact->inexact (min 2 r-geysers))) ; physics: 1-2 geysers of baseline recovery flow
        0.0))

  ;; Rate-based Vespene stoichiometry (eliminates `30*rate - g0` cliff oscillation at `120..250G`!):
  ;; Damp `g-rate-demand` smoothly ONLY when `g0` exceeds a genuine surplus (`350 + res_gas`),
  ;; while retaining acute mineral-starved dampening when `m0 < 100` & `g0 > max(162, res_gas + 100)`.
  (define g-rate-demand0
    (max (+ g-fac-sec
            fwd-tech-gas-sec
            (/ (exact->inexact res-gas-tot) MACRO-FLOW-HORIZON-SEC))
         zero-gas-recovery-sec
         (if (and (>= w-alive 22) (> r-geysers 0)) ; pro-data: >= 22 workers maintains steady midgame geyser harvest
             (* 1.65 (exact->inexact (min 2 r-geysers))) ; physics: ~1.65 G/sec per geyser baseline tech/upgrade flow
             0.0)))
  (define m-rate-demand
    (max 1.5 ; physics: >= 1.5 M/sec minimal mineral backbone demand floor
         (+ m-fac-sec
            m-worker-sec
            (/ (exact->inexact res-min-tot) MACRO-FLOW-HORIZON-SEC))))
  (define surplus-floor
    (+ 350.0 (exact->inexact res-gas-tot))) ; pro-data: > 350G above reserved gas begins smooth surplus taper
  (define gas-surplus-mult
    (clamp-fl (- 1.0 (/ (max 0.0 (- g0 surplus-floor)) 550.0)) 0.0 1.0)) ; governor-param: 550G smooth taper span
  (define g-rate-damped0 (* g-rate-demand0 gas-surplus-mult))

  (define min-starved-surplus-gas?
    (and (< m0 MACRO-MIN-STARVED-CUTOFF)
         (> g0 (max MACRO-GAS-SURPLUS-FLOOR
                    (+ (exact->inexact res-gas-tot) MACRO-GAS-SURPLUS-ABOVE-RES)))))
  (define g-rate-demand
    (if min-starved-surplus-gas?
        (* g-rate-damped0 (clamp-fl (/ m0 MACRO-MIN-STARVED-CUTOFF) 0.0 1.0))
        g-rate-damped0))

  (define y-m MACRO-MINERAL-RATE-PER-WORKER-SEC)
  (define tot-g-denom (max 1 r-geysers r-rich))
  (define y-g
    (* MACRO-GAS-RATE-PER-WORKER-SEC
       (/ (+ (exact->inexact (- tot-g-denom (min tot-g-denom r-rich)))
             (* MACRO-RICH-GAS-MULTIPLIER (exact->inexact (min tot-g-denom r-rich))))
          (exact->inexact tot-g-denom))))

  (define max-gas-slots (* SC2-IDEAL-WORKERS-PER-GEYSER r-geysers))
  (define max-allowed-g (min max-gas-slots (max 0 (- w-alive MACRO-MIN-MINERAL-BACKBONE))))
  (define g-star-raw
    (cond
      [(<= max-allowed-g 0) 0]
      [(and bo-saturate-geysers? (not min-starved-surplus-gas?))
       max-allowed-g] ; physics: saturate BO-constructed geysers unless #:pull-off-gas is active
      [(<= g-rate-demand 1e-6) 0]
      [else
       (define gw-effort (/ g-rate-demand y-g))
       (define mw-effort (/ m-rate-demand y-m))
       (define frac (/ gw-effort (max 1e-6 (+ mw-effort gw-effort))))
       (inexact->exact (round (* (exact->inexact w-alive) frac)))]))

  (define g-star-pulled
    (max 0 (- (min max-allowed-g g-star-raw) (max 0 active-gas-pull-count))))
  ;; Guarantee >= 3 gas workers when 0-gas recovery triggers and workers/geysers permit
  (define g-star
    (if (and (> zero-gas-recovery-sec 0.0)
             (= active-gas-pull-count 0)
             (>= max-allowed-g 3)
             (< g-star-pulled 3))
        3 ; physics: 1 saturated geyser (3 workers) minimum recovery floor
        g-star-pulled))

  (define m-demand-per-min (* 60.0 (+ m-fac-sec m-worker-sec)))
  (define g-demand-per-min (* 60.0 (max (+ g-fac-sec fwd-tech-gas-sec)
                                        (/ (exact->inexact res-gas-tot) MACRO-FLOW-HORIZON-SEC))))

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
