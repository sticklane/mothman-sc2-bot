#lang racket/base

;; =============================================================================
;; Stage 1 Controller: Supply Lead-Time Governor (`lib/macro/supply-governor.rkt`)
;;
;; Computes supply required over one provider construction cycle (`20.5s` P/T,
;; `18.0s` Zerg) from active/completing producer burn rates clamped by live
;; economy throughput plus Warp-Gate/Larva burst headroom (`< 2.0%` supply block).
;; =============================================================================

(require racket/list
         racket/math
         "../sc2-game-constants.rkt"
         (only-in "../perception/frame-perception.rkt"
                  frame-perception?
                  frame-perception-ally-ths
                  frame-perception-ally-all-grid
                  frame-perception-enemy-all-grid
                  spatial-grid-entries
                  spatial-grid-count
                  fp-entry-sym
                  fp-entry-x
                  fp-entry-y
                  fp-entry-bldg?
                  fp-entry-ready-ally?
                  fp-entry-combat?
                  fp-entry-unit
                  fp-grid-ormap-within)
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt")

(provide MACRO-SUPPLY-LEAD-PT-SEC
         MACRO-SUPPLY-LEAD-ZERG-SEC
         compute-supply-burn-and-headroom
         natural-covers-pool-defense?
         run-supply-governor!)

(define MACRO-SUPPLY-LEAD-PT-SEC     20.5) ; physics: 18.0s Depot/Pylon build + 2.5s worker walk
(define MACRO-SUPPLY-LEAD-ZERG-SEC   18.0) ; physics: 17.9s Overlord morph from Larva (0s walk)
(define MACRO-WORKER-CYCLE-SEC       12.0) ; physics: 12.0s LotV SCV/Probe/Drone cycle
(define MACRO-PRE16-OPENING-CUTOFF   15)   ; pro-data: <= 15 supply yields to 14-Depot/Pylon/Overlord BO step
(define MACRO-CONCURRENT-CAP-EARLY   54)   ; governor-param: < 54 cap -> max 1 concurrent provider unless wave-burst active
(define MACRO-CONCURRENT-CAP-MID     96)   ; governor-param: 54..95 cap -> max 2 concurrent providers; >= 96 -> max 3
(define MACRO-WAVE-LEAD-MIN-CAP      46)   ; pro-data: >= 46 cap multi-facility production activates wave-burst headroom floor
(define MACRO-WAVE-BURST-CONC-CAP    46)   ; pro-data: >= 46 cap allows 2 concurrent providers when headroom < 1.5 * wave_supply
(define MACRO-WAVE-DEFICIT-MULT      1.5)  ; physics: < 1.5x single-wave supply headroom triggers concurrent double provider
(define MACRO-ECON-CLAMP-FLOOR       0.30) ; governor-param: 0.30 floor prevents zero-headroom on low harvesters
(define MACRO-ZERG-AVG-LARVA-SUP     1.65) ; physics: weighted Roach/Hydra/Drone/Ling supply per Larva
(define MACRO-TERRAN-BURST-BANK      300)  ; physics: >= 300M bank enables simultaneous multi-queue cycle rollover

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

(define (ht-fl ht k [d 0.0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (max 0.0 (exact->inexact v))
            d))
      d))

(define (clamp-fl v lo hi)
  (max lo (min hi (exact->inexact v))))

(define (lead-time-for-race race)
  (if (eq? race 'Zerg)
      MACRO-SUPPLY-LEAD-ZERG-SEC
      MACRO-SUPPLY-LEAD-PT-SEC))

;; Effective facility count including completing facilities weighted by `(T_sup - t_rem) / T_sup`.
(define (completing-weighted-count rdy tot etas sym t-sup)
  (define rc (count-equivalent-structures rdy sym))
  (define tc (count-equivalent-structures tot sym))
  (define pend (max 0 (- tc rc)))
  (define explicit-eta
    (and (hash? etas)
         (or (hash-ref etas sym #f)
             (and (eq? sym 'gateway) (hash-ref etas 'warp-gate #f)))))
  (define w-pend
    (cond
      [(<= pend 0) 0.0]
      [(and (real? explicit-eta) (< explicit-eta +inf.0))
       (define t-rem (max 0.0 (exact->inexact explicit-eta)))
       (if (< t-rem t-sup)
           (* (exact->inexact pend) (/ (- t-sup t-rem) t-sup))
           0.0)]
      [else
       ;; When explicit per-building ETA is absent, weight pending facilities at 0.35
       (* 0.35 (exact->inexact pend))])) ; governor-param: 0.35 expected completing-facility weight without ETA
  (+ (exact->inexact rc) w-pend))

;; Wave-burst facility count: any WarpGate / combat facility completing within `t-sup`
;; fires a full unit cycle before the newly started Pylon/Depot completes.
(define (wave-completing-count rdy tot etas sym t-sup)
  (define rc (count-equivalent-structures rdy sym))
  (define tc (count-equivalent-structures tot sym))
  (define pend (max 0 (- tc rc)))
  (define explicit-eta
    (and (hash? etas)
         (or (hash-ref etas sym #f)
             (and (eq? sym 'gateway) (hash-ref etas 'warp-gate #f)))))
  (define w-pend
    (cond
      [(<= pend 0) 0.0]
      [(and (real? explicit-eta) (< explicit-eta +inf.0))
       (if (<= (max 0.0 (exact->inexact explicit-eta)) t-sup)
           (exact->inexact pend) ; physics: facility completing <= t_sup fires a full wave inside provider lead time
           0.0)]
      [else
       (* 0.65 (exact->inexact pend))])) ; governor-param: 0.65 expected completing-facility wave weight without ETA
  (+ (exact->inexact rc) w-pend))

(define (count-active-worker-ths race rdy tot)
  (define r-bases
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy 'nexus)]
           [else      (count-equivalent-structures rdy 'command-center)])))
  (define morphing-terr-ths
    (if (eq? race 'Terran)
        (+ (max 0 (- (ht-int tot 'orbital-command) (ht-int rdy 'orbital-command)))
           (max 0 (- (ht-int tot 'planetary-fortress) (ht-int rdy 'planetary-fortress))))
        0))
  (max 0 (- r-bases morphing-terr-ths)))

;; Returns `(values s-req-int burn-per-sec burst-sup)` for diagnostic & test inspection.
(define (compute-supply-burn-and-headroom ledger input
                                          #:reaper-expand? [reaper-expand? #f]
                                          #:worker-target [worker-target 44])
  (define race (macro-step-input-race input))
  (define t-sup (lead-time-for-race race))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define units (macro-step-input-unit-counts input))
  (define workers (+ (macro-step-input-mineral-harvesters input)
                     (macro-step-input-gas-harvesters input)))
  ;; 1. TownHall worker supply burn (`0.0` for Zerg since Larva burn covers Drones + combat;
  ;; exclude Terran CCs currently morphing into Orbital/PF since morphing CCs cannot train SCVs)
  (define active-worker-ths (count-active-worker-ths race rdy tot))
  (define workers-below-target? (< workers worker-target))
  (define s-th-sec
    (if (and (not (eq? race 'Zerg)) workers-below-target? (> active-worker-ths 0))
        (/ (exact->inexact active-worker-ths) MACRO-WORKER-CYCLE-SEC)
        0.0))

  ;; 2. Combat facility supply burn + max full-utilization resource drain `(m-max, g-max)`
  (define-values (s-combat-sec m-max-sec g-max-sec)
    (case race
      [(Terran)
       (define n-rax (completing-weighted-count rdy tot etas 'barracks t-sup))
       (define n-rtl (min n-rax (completing-weighted-count rdy tot etas 'barracks-techlab t-sup)))
       (define n-rrx (min (max 0.0 (- n-rax n-rtl))
                          (completing-weighted-count rdy tot etas 'barracks-reactor t-sup)))
       (define n-rnk (max 0.0 (- n-rax n-rtl n-rrx)))

       (define n-fac (completing-weighted-count rdy tot etas 'factory t-sup))
       (define n-ftl (min n-fac (completing-weighted-count rdy tot etas 'factory-techlab t-sup)))
       (define n-frx (min (max 0.0 (- n-fac n-ftl))
                          (completing-weighted-count rdy tot etas 'factory-reactor t-sup)))
       (define n-fnk (max 0.0 (- n-fac n-ftl n-frx)))

       (define n-sp (completing-weighted-count rdy tot etas 'starport t-sup))
       (define n-stl (min n-sp (completing-weighted-count rdy tot etas 'starport-techlab t-sup)))
       (define n-srx (min (max 0.0 (- n-sp n-stl))
                          (completing-weighted-count rdy tot etas 'starport-reactor t-sup)))
       (define n-snk (max 0.0 (- n-sp n-stl n-srx)))

       (define sb
         (+ (* n-rnk (/ 1.0 18.0))  ; physics: Marine 1 sup / 18s
            (* n-rrx (/ 2.0 18.0))  ; physics: Reactor 2 Marines / 18s
            (* n-rtl (/ 2.0 21.0))  ; physics: Marauder 2 sup / 21s
            (* n-fnk (/ 2.0 21.0))  ; physics: Hellion/Mine 2 sup / 21s
            (* n-frx (/ 4.0 21.0))  ; physics: Reactor Factory 4 sup / 21s
            (* n-ftl (/ 3.0 32.0))  ; physics: Siege Tank 3 sup / 32s
            (* n-snk (/ 2.0 30.0))  ; physics: Medivac/Viking 2 sup / 30s
            (* n-srx (/ 4.0 30.0))  ; physics: Reactor Starport 4 sup / 30s
            (* n-stl (/ 3.0 38.0)))); physics: Banshee/Raven/BC ~3 sup / 38s
       (define mm
         (+ (* (+ n-rnk (* 2.0 n-rrx)) 2.78)
            (* n-rtl 4.76)
            (* (+ n-fnk (* 2.0 n-frx)) 4.50)
            (* n-ftl 4.69)
            (* (+ n-snk (* 2.0 n-srx)) 4.15)
            (* n-stl 3.95)))
       (define gm
         (+ (* n-rtl 1.19)
            (* n-ftl 3.91)
            (* (+ n-snk (* 2.0 n-srx)) 3.10)
            (* n-stl 3.60)))
       (values sb mm gm)]

      [(Protoss)
       (define n-gw (completing-weighted-count rdy tot etas 'gateway t-sup))
       (define n-rb (completing-weighted-count rdy tot etas 'robotics-facility t-sup))
       (define n-sg (completing-weighted-count rdy tot etas 'stargate t-sup))
       (define sb
         (+ (* n-gw (/ 2.0 23.0))   ; physics: Gateway/WarpGate 2 sup / ~23s cooldown
            (* n-rb (/ 3.8 36.0))   ; physics: Immortal(4)/Colossus(6)/Disruptor(3) / ~36s
            (* n-sg (/ 3.8 38.0)))) ; physics: VoidRay(4)/Tempest(4)/Carrier(6) / ~38s
       (define mm (+ (* n-gw 4.35) (* n-rb 6.50) (* n-sg 5.80)))
       (define gm (+ (* n-gw 1.65) (* n-rb 3.80) (* n-sg 4.10)))
       (values sb mm gm)]

      [else
       (define n-h (completing-weighted-count rdy tot etas 'hatchery t-sup))
       (define queens (count-equivalent-units units 'queen))
       (define inj-hatches (min n-h (exact->inexact queens)))
       (define larva-sec
         (+ (* n-h (/ 1.0 11.0))          ; physics: 1 natural Larva / 11s per Hatchery
            (* inj-hatches (/ 3.0 29.0)))); physics: 3 injected Larva / 29s per Queen-covered Hatchery
       (define sb (* larva-sec MACRO-ZERG-AVG-LARVA-SUP))
       (define mm (* larva-sec 72.0))
       (define gm (* larva-sec 24.0))
       (values sb mm gm)]))

  ;; 3. Income feasibility clamp on combat facility burn
  (define r-m (resource-ledger-m-rate-sec ledger))
  (define r-g (resource-ledger-g-rate-sec ledger))
  (define avail-m (resource-ledger-avail-min ledger))
  (define bank-boost-sec (/ (exact->inexact (max 0 (- avail-m 200))) 30.0)) ; physics: banked minerals fund immediate cycles
  (define eta-econ
    (clamp-fl (/ (+ r-m bank-boost-sec (* 1.5 r-g))
                 (max 1.0 (+ m-max-sec (* 1.5 g-max-sec))))
              MACRO-ECON-CLAMP-FLOOR
              1.0))

  ;; 4. Instantaneous burst headroom (Warp-Gate uncooled wave / standing Larva)
  (define s-burst
    (case race
      [(Protoss)
       (define open-wg (ledger-open-slot-count ledger 'warp-gate))
       (* 2.0 (exact->inexact (min open-wg (quotient avail-m 100))))] ; physics: 2 sup / 100M Zealot warp-in
      [(Zerg)
       (define open-lv (ledger-open-slot-count ledger 'larva))
       (exact->inexact (min open-lv (quotient avail-m 50)))] ; physics: 1 sup / 50M Drone/Ling pair
      [else
       (if (and (>= (macro-step-input-supply-cap input) 38) ; pro-data: >= 2-base multi-queue rollover
                (>= avail-m MACRO-TERRAN-BURST-BANK))       ; physics: >= 300M bank burst buffer
           2.0
           0.0)]))

  ;; Minimum safety buffer once past opening 15-supply so transitions never clip 0 free supply
  (define cap (macro-step-input-supply-cap input))
  (define r-bases-sup
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy 'nexus)]
           [else      (count-equivalent-structures rdy 'command-center)])))
  (define multi-base-or-66cap? (or (>= r-bases-sup 2) (>= cap 66)))
  ;; Live observations report facility timers. Simulations report the occupied
  ;; slot (e.g. townhall-bare for an Orbital) and omit timers for open slots.
  (define slots (macro-step-input-slot-next-free-sec input))
  (define open (macro-step-input-open-slots input))
  (define cc-eta
    (and reaper-expand?
         (or (ht-fl slots 'townhall #f) (ht-fl slots 'townhall-any #f)
             (ht-fl slots 'townhall-bare #f)
             (and (positive? (ht-int open 'townhall-any)) 0.0))))
  (define rax-eta
    (and reaper-expand?
         (or (ht-fl slots 'barracks #f) (ht-fl slots 'barracks-naked #f)
             (and (positive? (ht-int open 'barracks-naked)) 0.0))))
  (define single-rax-expand?
    (and cc-eta rax-eta (eq? race 'Terran)
         (= cap (+ SC2-TOWN-HALL-SUPPLY-PROVIDED SC2-SUPPLY-PER-PROVIDER))
         (= (ht-int rdy 'barracks) 1)
         (= (ht-int tot 'barracks) 1)
         (zero? (+ (ht-int tot 'factory) (ht-int tot 'starport)
                   (ht-int tot 'barracks-reactor) (ht-int tot 'barracks-techlab)))))
  (define safety-floor
    (cond
      [(< cap 23) 2]  ; physics: 1-base early opening 2-supply margin
      [single-rax-expand? 2] ; physics: leave room for at least one SCV and one Marine
      [(< cap 30) 4]  ; physics: early 2nd-provider 4-supply margin
      [(and (memq race '(Protoss Terran)) (>= cap 100)) 16] ; physics: 3+ base multi-Reactor / Warp-Gate 2-provider margin
      [(>= cap 108) 16] ; physics: 4+ Hatchery Zerg Larva burst 2-Overlord margin
      [(and (memq race '(Protoss Terran)) (>= cap 84)) 12] ; physics: 3-base P/T simultaneous wave 1.5-provider margin
      [(and (memq race '(Protoss Terran)) (>= cap 66)) 8] ; physics: >=66 cap multi-facility 1-provider margin
      [else 6]))      ; physics: 1-2 base early multi-facility 6-supply margin

  (define wave-supply
    (compute-facility-wave-supply race rdy tot etas units t-sup
                                  #:active-worker-ths active-worker-ths
                                  #:workers-below-target? workers-below-target?))
  (define wave-worker-sup
    (if (and (not (eq? race 'Zerg)) workers-below-target?)
        (exact->inexact active-worker-ths)
        0.0))
  (define wave-combat-sup (max 0.0 (- wave-supply wave-worker-sup)))
  (define wave-req
    (if (or (>= cap 84) ; pro-data: >=84 cap 3-base multi-facility production always activates wave-burst floor
            (and (>= cap MACRO-WAVE-LEAD-MIN-CAP)
                 multi-base-or-66cap?
                 (>= wave-combat-sup 14.0))) ; physics: >=14 supply single-wave burst (e.g. >=5-6 WG/Rax+tech) unlocks early cap=46..83 wave headroom
        (inexact->exact
         (ceiling (* 1.00 eta-econ wave-supply))) ; physics: 1.0x econ-feasible simultaneous facility + worker wave burst
        0))

  (define eff-burn-sec (+ s-th-sec (* eta-econ s-combat-sec)))
  ;; A queued Reaper or SCV has already consumed its supply. With exactly one
  ;; producer of each kind, count new starts before a Depot could finish.
  (define (starts eta cycle)
    (exact-ceiling (/ (max 0.0 (- t-sup eta)) cycle)))
  (define raw-req
    (if single-rax-expand?
        (+ (starts cc-eta MACRO-WORKER-CYCLE-SEC)
           (starts rax-eta 18.0)) ; physics: 18s Marine cycle on a bare Barracks
        (inexact->exact (ceiling (+ (* t-sup eff-burn-sec) s-burst)))))
  (values (max safety-floor wave-req raw-req) eff-burn-sec s-burst))

(define NON-SHOOTER-SUPPORT-SYMS
  '(observer observer-siege-mode overseer overseer-siege-mode
    overlord overlord-transport warp-prism warp-prism-phasing medivac))

(define (find-unpowered-protoss-repower-xy input)
  (define fp (macro-step-input-perception input))
  (and (eq? (macro-step-input-race input) 'Protoss)
       (frame-perception? fp)
       (let* ([agrid (frame-perception-ally-all-grid fp)]
              [egrid (frame-perception-enemy-all-grid fp)]
              [av (spatial-grid-entries agrid)]
              [acnt (spatial-grid-count agrid)])
         (for/or ([i (in-range acnt)])
           (define e (vector-ref av i))
           (define uh (fp-entry-unit e))
           (and (hash? uh)
                (sc2-structure-requires-pylon-power? (fp-entry-sym e))
                (let ([bp (hash-ref uh 'build-progress (hash-ref uh 'build_progress 1.0))])
                  (or (not (real? bp)) (>= (exact->inexact bp) SC2-BUILD-COMPLETE-PROGRESS)))
                (eq? (hash-ref uh 'powered?
                               (hash-ref uh 'is-powered
                                         (hash-ref uh 'is_powered #t)))
                     #f)
                (let ([ux (fp-entry-x e)]
                      [uy (fp-entry-y e)])
                  (and (not (fp-grid-ormap-within
                             agrid ux uy 6.45 ; physics: 6.45t Pylon power radius
                             (lambda (pe _d2)
                               (memq (fp-entry-sym pe) '(pylon warp-prism-phasing)))
                             #:include-bldgs? #t))
                       (not (fp-grid-ormap-within
                             egrid ux uy 11.0 ; physics: 0 enemy shooters within 11.0t prevents incomplete Pylon snipe loop
                             (lambda (pe _d2)
                               (define ps (fp-entry-sym pe))
                               (or (and (fp-entry-combat? pe)
                                        (not (fp-entry-bldg? pe))
                                        (not (memq ps NON-SHOOTER-SUPPORT-SYMS)))
                                   (memq ps '(photon-cannon bunker planetary-fortress spine-crawler auto-turret))))
                             #:include-bldgs? #t))
                       (cons ux uy))))))))

;; A supply Pylon can power the next mineral line while its Nexus warps in.
;; Use the actual foundation, since the order of expansions varies by spawn.
(define (outer-supply-xy input free)
  (define fp (macro-step-input-perception input))
  (define anchors (macro-step-input-anchors-xy input))
  (define (anchor key) (and (hash? anchors) (hash-ref anchors key #f)))
  (define main (anchor 'main))
  (define natural (anchor 'natural))
  (define safe? (anchor 'outer-supply-safe?))
  (define (point? pt) (and (pair? pt) (real? (car pt)) (real? (cdr pt))))
  (define (near? x y pt radius)
    (<= (+ (sqr (- x (car pt))) (sqr (- y (cdr pt)))) (sqr radius)))
  (and (frame-perception? fp) (procedure? safe?) (point? main) (point? natural)
       (let ([grid (frame-perception-ally-all-grid fp)]
             [walking (hash-ref (or (anchor 'walking-sites) (hasheq)) 'pylon '())])
         (define (covered? pt)
           (fp-grid-ormap-within
            grid (car pt) (cdr pt) 16.0 ; physics: Main and Natural placement zones
            (lambda (e _d2) (and (eq? (fp-entry-sym e) 'pylon) (fp-entry-ready-ally? e)))))
         (define radius 10.0) ; physics: same power anchor radius as outer static defense
         (and (covered? main) (covered? natural)
              (for/or ([th (in-list (frame-perception-ally-ths fp))]
                       #:unless (hash-ref th 'in-transit? #f))
                (define x (hash-ref th 'x #f))
                (define y (hash-ref th 'y #f))
                (define pt (cons x y))
                (and (point? pt)
                     (not (near? x y main 20.0)) ; physics: non-Main defense hint
                     (not (near? x y natural 16.0)) ; physics: separate mineral line
                     (not (fp-grid-ormap-within grid x y radius
                                                (lambda (e _d2) (eq? (fp-entry-sym e) 'pylon))))
                     (not (for/or ([site (in-list walking)]) (near? x y site radius)))
                     ;; Leave a provider of headroom for a longer Probe walk.
                     (or (>= free SC2-SUPPLY-PER-PROVIDER)
                         (fp-grid-ormap-within grid x y radius
                                               (lambda (e _d2) (eq? (fp-entry-sym e) 'probe))))
                     (safe? pt)
                     pt))))))

(define (natural-covers-pool-defense? input early-pool?)
  ;; Hatch-first ZvZ against a scouted early Pool. The incoming six supply
  ;; can cover two Queens and another pair of Larvae after the first wave.
  ;; Pro replays cf3ae2f3 and 9f0d0acc had Lings before
  ;; the third Overlord finished. Recheck construction on every step.
  (and early-pool?
       (eq? (macro-step-input-race input) 'Zerg)
       (eq? (macro-step-input-enemy-race input) 'Zerg)
       (let* ([rdy (macro-step-input-ready-bldg-counts input)]
              [tot (macro-step-input-total-bldg-counts input)]
              [etas (macro-step-input-in-progress-etas-sec input)]
              [units (macro-step-input-unit-counts input)]
              [free (- (macro-step-input-supply-cap input)
                       (macro-step-input-supply-used input))]
              [pool (if (positive? (ht-int rdy 'spawning-pool))
                        0.0 (ht-fl etas 'spawning-pool #f))])
         (and pool
              (positive? (ht-int tot 'spawning-pool))
              (= (ht-int tot 'hatchery) 2)
              (zero? (ht-int units 'queen))
              (zero? (ht-int units 'zergling))
              (case (ht-int rdy 'hatchery)
                [(1)
                 (define hatch (ht-fl etas 'hatchery #f))
                 (and hatch (>= free 3) ; physics: three Larvae can morph six Lings
                      (<= hatch (+ pool 11.0)))] ; physics: one natural Larva cycle
                [(2)
                 ;; Give the first Larva at the new base to the defenders.
                 (>= free SC2-HATCHERY-SUPPLY-PROVIDED)]
                [else #f])))))

;; Runs Stage 1 Supply Governor, committing or reserving `supply-depot`/`pylon`/`overlord`
;; into `ledger`. Returns count of providers committed or reserved this step.
(define (run-supply-governor! ledger input
                              #:reaper-expand? [reaper-expand? #f]
                              #:early-pool? [early-pool? #f]
                              #:wall-pressure? [wall-pressure? #f]
                              #:bo-owns-pre16-supply? [bo-owns-pre16-supply? #f]
                              #:worker-target [worker-target 44])
  (define race (macro-step-input-race input))
  (define sup-used (macro-step-input-supply-used input))
  (define sup-cap (macro-step-input-supply-cap input))
  (define pend-sup (max 0 (macro-step-input-pending-supply input)))
  (define t-sup (lead-time-for-race race))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define prov-sym (race-supply-sym race))
  (define bldg-pend-providers
    (max 0 (- (count-equivalent-structures tot prov-sym)
              (count-equivalent-structures rdy prov-sym))))
  (define bldg-prov-sup (* SC2-SUPPLY-PER-PROVIDER bldg-pend-providers))
  (define th-sym (race-expand-sym race))
  (define pend-ths
    (max 0 (- (count-equivalent-structures tot th-sym)
              (count-equivalent-structures rdy th-sym))))
  (define th-eta (ht-fl etas th-sym 50.0)) ; physics: > 20.5s default TownHall build remaining time
  (define th-sup-per
    (if (eq? race 'Zerg) SC2-HATCHERY-SUPPLY-PROVIDED SC2-TOWN-HALL-SUPPLY-PROVIDED))
  ;; Pending providers and town halls are separate inputs. A supply block
  ;; cannot reduce the capacity of an Overlord already morphing.
  (define prov-pend-sup (max bldg-prov-sup pend-sup))
  (define pend-th-supply
    (if (and (< sup-used sup-cap) ; physics: pend-th-supply = 0 whenever sup-used >= sup-cap so 71s Nexus never suppresses 8s unblock Pylon
             (> pend-ths 0)
             (<= th-eta t-sup))
        th-sup-per
        0))
  (define eff-pend-sup (+ prov-pend-sup pend-th-supply))
  (define hard-blocked?
    (and (>= sup-used (+ sup-cap eff-pend-sup))
         (< (+ sup-cap eff-pend-sup) SC2-MAX-SUPPLY)))
  (define in-prog-providers
    (max bldg-pend-providers (quotient prov-pend-sup SC2-SUPPLY-PER-PROVIDER)))
  (define repower-xy
    (and (eq? race 'Protoss)
         (= in-prog-providers 0)
         (find-unpowered-protoss-repower-xy input)))

  (cond
    ;; At 200 max cap (without an unpowered Protoss structure), zero providers needed
    [(and (not repower-xy) (>= (+ sup-cap eff-pend-sup) SC2-MAX-SUPPLY)) 0]
    [(natural-covers-pool-defense? input early-pool?) 0]
    ;; A second Gateway increases predicted supply demand before the first
    ;; can train. If supply already covers the first guard, protect its cost
    ;; during the Pylon lead time as well as on the first idle frame.
    [(and wall-pressure? (not repower-xy)
          (= (count-equivalent-structures tot 'nexus) 1)
          (zero? (count-equivalent-structures tot 'cybernetics-core))
          (or (positive? (ht-int (resource-ledger-open-slots ledger) 'gateway))
              (and (zero? (count-equivalent-structures rdy 'gateway))
                   (positive? (count-equivalent-structures tot 'gateway))
                   (<= (ht-fl etas 'gateway +inf.0) t-sup)))
          (zero? (ht-int (macro-step-input-unit-counts input) 'zealot))
          (let* ([guard (lookup-sc2-tech-node 'zealot)]
                 [cost (sc2-tech-node-min-cost guard)]
                 [bank (resource-ledger-avail-min ledger)])
            (and (>= (- sup-cap sup-used) (sc2-tech-node-supply-cost guard))
                 (< bank (+ cost (sc2-tech-node-min-cost (lookup-sc2-tech-node 'pylon)))))))
     0]
    ;; Yield pre-16 supply to `bo-executor` for exact 14-Depot / 14-Pylon / 14-Overlord openings
    [(and (not repower-xy)
          (<= sup-used MACRO-PRE16-OPENING-CUTOFF) ; pro-data: <= 15 supply opening yield
          bo-owns-pre16-supply?
          (not hard-blocked?))
     0]
    [else
     (define-values (s-req _burn _burst)
       (compute-supply-burn-and-headroom ledger input #:worker-target worker-target
                                         #:reaper-expand? reaper-expand?))
     (define s-eff-free (- (min SC2-MAX-SUPPLY (+ sup-cap eff-pend-sup)) sup-used))
     (define raw-need
       (max (if repower-xy 1 0)
            (if (or (>= (+ sup-cap eff-pend-sup) SC2-MAX-SUPPLY) (>= s-eff-free s-req))
                0
                (inexact->exact (ceiling (/ (exact->inexact (- s-req s-eff-free))
                                            (exact->inexact SC2-SUPPLY-PER-PROVIDER)))))))

     ;; Concurrency cap on in-progress supply providers (excluding slow 71s TownHalls)
     (define workers-now (+ (macro-step-input-mineral-harvesters input)
                            (macro-step-input-gas-harvesters input)))
     (define active-worker-ths-now (count-active-worker-ths race rdy tot))
     (define wave-supply
       (compute-facility-wave-supply race rdy tot etas (macro-step-input-unit-counts input) t-sup
                                     #:active-worker-ths active-worker-ths-now
                                     #:workers-below-target? (< workers-now worker-target)))
     (define r-bases-conc
       (max 1
            (case race
              [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
              [(Protoss) (count-equivalent-structures rdy 'nexus)]
              [else      (count-equivalent-structures rdy 'command-center)])))
     (define wave-deficit-conc?
       (and (>= sup-cap MACRO-WAVE-BURST-CONC-CAP)
            (or (>= sup-cap 66)
                (and (>= r-bases-conc 2)
                     (>= (- wave-supply (if (and (not (eq? race 'Zerg)) (< workers-now worker-target))
                                            (exact->inexact active-worker-ths-now)
                                            0.0))
                         14.0))) ; physics: 2-base cap=46..65 unlocks double provider only on >=14 supply combat wave
            (< (exact->inexact s-eff-free) (* MACRO-WAVE-DEFICIT-MULT wave-supply)))) ; physics: < 1.5x wave burst headroom triggers concurrent double provider
     (define live-free-sup (- sup-cap sup-used))
     (define near-cap-urgent?
       (and (>= sup-cap MACRO-WAVE-LEAD-MIN-CAP)
            (<= live-free-sup 2))) ; physics: <= 2 live free supply requires immediate unblock slot
     (define post-loss-parallel-recovery?
       (and (<= live-free-sup 0) ; physics: live supply block (e.g. 46/39 post-Depot loss)
            (<= s-eff-free SC2-CRITICAL-LOW-SUPPLY)
            (>= (resource-ledger-avail-min ledger)
                (if (= in-prog-providers 0) 200 100)))) ; physics: 200M funds 2 parallel Depots; 100M funds 2nd Depot alongside 1 WIP
     (define base-max-concurrent
       (+ (cond
            [(>= sup-cap MACRO-CONCURRENT-CAP-MID) 3]
            [(or (>= sup-cap MACRO-CONCURRENT-CAP-EARLY) wave-deficit-conc?) 2]
            [else 1])
          (if (or hard-blocked? near-cap-urgent? repower-xy) 1 0)))
     (define max-concurrent
       (cond
         [(and hard-blocked?
               (>= (resource-ledger-avail-min ledger) 200)) ; physics: >= 200M while sup-used >= sup-cap + eff-pend-sup unlocks parallel recovery
          (max 2 base-max-concurrent (min 3 (add1 in-prog-providers)))]
         [post-loss-parallel-recovery?
          (max 2 base-max-concurrent)]
         [else base-max-concurrent]))
     (define allowed-new (max 0 (- max-concurrent in-prog-providers)))
     (define n-to-schedule (min raw-need allowed-new))

     (cond
       [(<= n-to-schedule 0) 0]
       [else
        (define node (lookup-sc2-tech-node prov-sym))
        (define slot (resolve-producer-slot-for-node ledger prov-sym))
        (define tier
          (if (or repower-xy
                  (<= s-eff-free SC2-CRITICAL-LOW-SUPPLY)
                  (<= live-free-sup SC2-CRITICAL-LOW-SUPPLY))
              'T0-survival
              'T1-core))
        (define dur (tech-node-slot-duration-sec node))
        (define m-cost (sc2-tech-node-min-cost node))
        (define g-cost (sc2-tech-node-gas-cost node))
        (define first-hint
          (or repower-xy
              (and (eq? race 'Protoss) (eq? tier 'T1-core) (>= r-bases-conc 2)
                   (outer-supply-xy input s-eff-free))))

        (let loop ([rem n-to-schedule] [scheduled 0])
          (if (<= rem 0)
              scheduled
              (let* ([repower-first? (and (= scheduled 0) (pair? repower-xy))]
                     [req (ledger-request prov-sym
                                          'supply
                                          tier
                                          (tech-node-action-kind node)
                                          m-cost
                                          g-cost
                                          0
                                          slot
                                          dur
                                          1
                                          (and (zero? scheduled) first-hint)
                                          (cond
                                            [repower-first? 'repower-unpowered-bldg]
                                            [hard-blocked?  'supply-unblock]
                                            [else           'supply-lead-time]))]
                     [committed (ledger-try-commit! ledger req)])
                (cond
                  [committed
                   (loop (sub1 rem) (add1 scheduled))]
                  [(ledger-reserve! ledger req)
                   ;; Reserve at most 1 provider ahead when waiting on minerals/larva
                   (add1 scheduled)]
                  [else scheduled]))))])]))

;; Simultaneous single-wave supply consumed if all active/completing combat facilities
;; plus active TownHall worker queues (or Hatchery + inject Larva cycles) roll over
;; together during one provider build cycle.
(define (compute-facility-wave-supply race rdy tot etas units t-sup
                                      #:active-worker-ths [active-worker-ths 0]
                                      #:workers-below-target? [workers-below-target? #t])
  (define worker-wave-sup
    (if (and (not (eq? race 'Zerg)) workers-below-target? (> active-worker-ths 0))
        (exact->inexact active-worker-ths) ; physics: 1 supply per active Nexus/CC Probe/SCV wave
        0.0))
  (case race
    [(Terran)
     (define n-rax (wave-completing-count rdy tot etas 'barracks t-sup))
     (define n-rtl (min n-rax (wave-completing-count rdy tot etas 'barracks-techlab t-sup)))
     (define n-rrx (min (max 0.0 (- n-rax n-rtl))
                        (wave-completing-count rdy tot etas 'barracks-reactor t-sup)))
     (define n-rnk (max 0.0 (- n-rax n-rtl n-rrx)))
     (define n-fac (wave-completing-count rdy tot etas 'factory t-sup))
     (define n-ftl (min n-fac (wave-completing-count rdy tot etas 'factory-techlab t-sup)))
     (define n-frx (min (max 0.0 (- n-fac n-ftl))
                        (wave-completing-count rdy tot etas 'factory-reactor t-sup)))
     (define n-fnk (max 0.0 (- n-fac n-ftl n-frx)))
     (define n-sp (wave-completing-count rdy tot etas 'starport t-sup))
     (define n-stl (min n-sp (wave-completing-count rdy tot etas 'starport-techlab t-sup)))
     (define n-srx (min (max 0.0 (- n-sp n-stl))
                        (wave-completing-count rdy tot etas 'starport-reactor t-sup)))
     (define n-snk (max 0.0 (- n-sp n-stl n-srx)))
     (+ worker-wave-sup
        (* 1.0 n-rnk)  ; physics: 1 Marine supply per naked Barracks
        (* 2.0 n-rrx)  ; physics: 2 Marines supply per Reactor Barracks
        (* 2.0 n-rtl)  ; physics: 2 Marauder supply per TechLab Barracks
        (* 2.0 n-fnk)  ; physics: 2 Hellion/Mine supply per naked Factory
        (* 4.0 n-frx)  ; physics: 4 Hellion/Mine supply per Reactor Factory
        (* 3.0 n-ftl)  ; physics: 3 Siege Tank supply per TechLab Factory
        (* 2.0 n-snk)  ; physics: 2 Medivac/Viking supply per naked Starport
        (* 4.0 n-srx)  ; physics: 4 Medivac/Viking supply per Reactor Starport
        (* 3.0 n-stl))]; physics: 3 Raven/Banshee/BC supply per TechLab Starport
    [(Protoss)
     (define n-gw (wave-completing-count rdy tot etas 'gateway t-sup))
     (define n-rb (wave-completing-count rdy tot etas 'robotics-facility t-sup))
     (define n-sg (wave-completing-count rdy tot etas 'stargate t-sup))
     (+ worker-wave-sup
        (* 2.0 n-gw)               ; physics: 2 supply per ready/completing Gateway/WarpGate wave
        (* 4.0 (+ n-rb n-sg)))]    ; physics: ~4 supply per ready/completing Robo/Stargate cycle
    [else
     (define n-h (completing-weighted-count rdy tot etas 'hatchery t-sup))
     (define queens (count-equivalent-units units 'queen))
     (define inj-hatches (min n-h (exact->inexact queens)))
     (* 0.38 3.0 (+ n-h inj-hatches) MACRO-ZERG-AVG-LARVA-SUP)])) ; physics: 18s Hatchery + inject Larva wave supply
