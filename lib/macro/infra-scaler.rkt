#lang racket/base

;; =============================================================================
;; Stage 5 Controller: Steady-State Infrastructure Scaler
;; (`lib/macro/infra-scaler.rkt`)
;;
;; Scales production facilities, Terran TechLab/Reactor stoichiometry, Zerg Queens
;; & Macro Hatcheries, and upgrade bays strictly from resource flow conservation:
;;   1. `N*_F` matches combat mineral flow (+ smooth bank-flush above 600M) to
;;      per-facility mineral throughput weighted by `comp-mix`.
;;   2. Terran TechLab/Reactor ratio `rho_TL(F)` matches TechLab unit build-time
;;      share on Barracks, Factory, and Starport.
;;   3. Zerg Queens scale on `'townhall-any` (`Q* <= 8`) and Macro Hatcheries trigger
;;      when mineral flow exceeds Larva spending capacity by > 20%.
;;   4. Upgrade bays scale `1 -> 2` on >= 3 bases with safe army coverage.
;; =============================================================================

(require racket/list
         racket/math
         "../../builds/schema.rkt"
         "../sc2-game-constants.rkt"
         "../opponent-world-model.rkt"
         "../plan/pro-curves.rkt"
         "../neural/goal-cortex.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt"
         "worker-and-expand-governor.rkt")

(provide plan-terran-addons!
         run-infra-scaler!)

(define INFRA-BANK-FLUSH-PIVOT-MIN   350.0) ; physics: > 350M bank flushes into extra facilities over 36s
(define INFRA-BANK-FLUSH-WINDOW-SEC  36.0)  ; governor-param: 36s bank-flush amortization window
(define INFRA-GOAL-SCALE-FLOOR       0.45)  ; governor-param: >= 0.45 neural infra activation enables smooth scaling
(define INFRA-THROUGHPUT-HEADROOM    1.10)  ; governor-param: 1.10x facility capacity margin prevents float
(define INFRA-MAX-PENDING-PER-FAMILY 2)     ; governor-param: cap 2 concurrent builds per facility family
(define INFRA-ZERG-MACRO-HATCH-MIN   450)   ; physics: >= 450M required before adding Macro Hatchery
(define INFRA-ZERG-BANK-STARVED-MIN  650)   ; physics: >= 650M with <= 3 Larvae forces Macro Hatchery
(define INFRA-ZERG-LARVA-OVERFLOW    1.20)  ; governor-param: > 1.20x income/larva-drain triggers Macro Hatch
(define INFRA-SINGLE-BAY-MIN-WORKERS 28)    ; pro-data: >= 28 workers on >= 2 bases unlocks 1st upgrade bay
(define INFRA-DUAL-BAY-MIN-WORKERS   46)    ; pro-data: >= 46 workers on >= 3 bases unlocks 2nd P/T upgrade bay
(define INFRA-DUAL-BAY-MATURE-W      50)    ; pro-data: >= 50 workers unlocks Zerg 2nd bay & unsafe-army dual bay
(define INFRA-RUSH-DEFENSE-2ND-MIN   150)   ; physics: 150M exact cost of defensive Barracks/Gateway
(define INFRA-BACKBONE-RESERVE-SEC   15.0)  ; governor-param: <= 15.0s save horizon for missing Gate/Rax backbone

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

(define (ht-fl ht k [d 0.0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (exact->inexact v)
            d))
      d))

(define (clamp-int v lo hi)
  (max lo (min hi v)))

(define (single-facility-mineral-drain-sec family)
  (case family
    [(barracks)          3.80] ; physics: blended Marine/Marauder/Reactor per-Rax mineral burn/sec
    [(factory)           4.80] ; physics: Siege Tank / Hellion / Mine mineral burn/sec
    [(starport)          4.50] ; physics: Medivac / Viking / Liberator mineral burn/sec
    [(gateway)           4.20] ; physics: Zealot / Stalker / Adept mineral burn/sec
    [(robotics-facility) 6.20] ; physics: Immortal / Colossus / Disruptor mineral burn/sec
    [(stargate)          5.60] ; physics: VoidRay / Tempest / Carrier / Oracle mineral burn/sec
    [else                4.50]))

;; Computes Terran `desired-addons` hash and commits OR reserves missing addons at `'T1-core`
;; on bare facilities BEFORE Stage 6 unit filler can occupy them with naked units.
(define (plan-terran-addons! ledger input comp-mix handoff-active?
                             #:allow-reserve? [allow-reserve? #t])
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define p-upgs (macro-step-input-pending-upgrades input))
  (define committed-reqs (ledger-committed-requests ledger))
  (define out (make-hasheq))

  (for ([fac (in-list '(barracks factory starport))])
    (define tl-sym (string->symbol (string-append (symbol->string fac) "-techlab")))
    (define rx-sym (string->symbol (string-append (symbol->string fac) "-reactor")))
    (define bare-slot (string->symbol (string-append (symbol->string fac) "-bare")))

    (define same-step-tl
      (for/sum ([r (in-list committed-reqs)] #:when (eq? (ledger-request-id r) tl-sym))
        (ledger-request-count r)))
    (define same-step-rx
      (for/sum ([r (in-list committed-reqs)] #:when (eq? (ledger-request-id r) rx-sym))
        (ledger-request-count r)))
    (define n-rdy (ht-int rdy fac))
    (define have-tl (+ (count-equivalent-structures tot tl-sym) same-step-tl))
    (define have-rx (+ (ht-int tot rx-sym) same-step-rx))

    ;; Build-time weighted TechLab share across `comp-mix` units on `fac`
    (define-values (tl-time tot-time)
      (for/fold ([tlt 0.0] [tt 0.0]) ([(u w) (in-hash comp-mix)])
        (define node (lookup-sc2-tech-node u))
        (if (and node (> w 0.01) (eq? (sc2-tech-node-producer-slot node) fac))
            (let* ([bf (/ (exact->inexact (sc2-tech-node-build-frames node)) SC2-FASTER-FPS)]
                   [req-tl? (memq tl-sym (sc2-tech-node-prereqs node))]
                   [eff-t (* w (if req-tl? bf (* 0.5 bf)))]) ; physics: Reactor halves per-unit facility time
              (values (if req-tl? (+ tlt eff-t) tlt) (+ tt eff-t)))
            (values tlt tt))))

    (define need-bio-tl-upg?
      (and (eq? fac 'barracks)
           (or (not (or (memq 'stimpack r-upgs) (memq 'stimpack p-upgs)))
               (not (or (memq 'combat-shield r-upgs) (memq 'combat-shield p-upgs))))
           (> (+ (ht-fl comp-mix 'marine 0.0) (ht-fl comp-mix 'marauder 0.0)) 0.20)))
    ;; Law C: Prefer `starport-reactor` on Starport #1 whenever `(medivac + viking)` weight
    ;; exceeds `(raven + banshee + battlecruiser)` so Bio/Tank armies never starve for Medivacs/Vikings!
    (define starport1-prefer-reactor?
      (and (eq? fac 'starport)
           (= n-rdy 1)
           (> (+ (ht-fl comp-mix 'medivac 0.0)
                 (ht-fl comp-mix 'viking-fighter 0.0)
                 (ht-fl comp-mix 'viking 0.0))
              (+ (ht-fl comp-mix 'raven 0.0)
                 (ht-fl comp-mix 'banshee 0.0)
                 (ht-fl comp-mix 'battlecruiser 0.0)))))
    (define rho-tl (if (> tot-time 1e-6) (/ tl-time tot-time) 0.0))
    (define dual-fac-tl?
      (and (eq? fac 'factory)
           (or (and (>= n-rdy 3) (> tl-time 0.06)) ; pro-data: >= 3 Factories with Tank/Thor share unlocks 2nd TechLab
               (and (>= n-rdy 2)
                    (= have-rx 0)
                    (>= (ht-fl comp-mix 'siege-tank 0.0) 0.20))))) ; pro-data: >= 0.20 Siege Tank share sustains dual TechLab
    (define three-rax-bio-cap-tl1?
      (and (eq? fac 'barracks)
           (<= n-rdy 3) ; pro-data: <= 3 Barracks Bio convergence uses 1 TechLab + 2 Reactors
           (>= (ht-fl comp-mix 'marine 0.0)
               (* 0.65 (ht-fl comp-mix 'marauder 0.0))))) ; pro-data: Marine-inclusive Bio keeps 2x Reactor throughput
    (define target-tl
      (cond
        [starport1-prefer-reactor? 0]
        [three-rax-bio-cap-tl1?
         (min 1 (max (if (or (> tl-time 0.02) need-bio-tl-upg?) 1 0)
                     (inexact->exact (round (* (exact->inexact n-rdy) rho-tl)))))]
        [else
         (min n-rdy
              (max (if dual-fac-tl? 2 0)
                   (if (or (> tl-time 0.02) need-bio-tl-upg?) 1 0)
                   (inexact->exact (round (* (exact->inexact n-rdy) rho-tl)))))]))
    (define target-rx
      (if (> (+ tot-time (if (or need-bio-tl-upg? starport1-prefer-reactor?) 1.0 0.0)) 1e-6)
          (max 0 (- n-rdy target-tl))
          0))

    (hash-set! out tl-sym target-tl)
    (hash-set! out rx-sym target-rx)

    (when (and handoff-active?
               (> (ledger-open-slot-count ledger bare-slot) 0)
               (not (slot-has-active-reservation? ledger bare-slot)))
      (define want-sym
        (cond
          [(< have-tl target-tl) tl-sym]
          [(< have-rx target-rx) rx-sym]
          [else #f]))
      (when want-sym
        (define is-techlab?
          (memq want-sym '(barracks-techlab factory-techlab starport-techlab)))
        (define open-tech-slot-needs-gas?
          (and (not is-techlab?)
               (> (+ (ledger-open-slot-count ledger 'factory-techlab)
                     (ledger-open-slot-count ledger 'starport-techlab)
                     (ledger-open-slot-count ledger 'starport))
                  0)
               (> (+ (ht-fl comp-mix 'siege-tank 0.0)
                     (ht-fl comp-mix 'viking-fighter 0.0)
                     (ht-fl comp-mix 'medivac 0.0)
                     (ht-fl comp-mix 'banshee 0.0)
                     (ht-fl comp-mix 'raven 0.0)
                     (ht-fl comp-mix 'liberator 0.0))
                  0.20))) ; governor-param: > 0.20 gas-unit share keeps ready Factory/Starport fed before 50G Reactor
        (when (or is-techlab?
                  (not open-tech-slot-needs-gas?)
                  (>= (resource-ledger-avail-gas ledger) 150)) ; physics: 50G Reactor + 100G reserve for Tank/Medivac/Viking
          (define anode (lookup-sc2-tech-node want-sym))
          ;; On >= 2 ready bases, a 50M/25G 1st TechLab (`have-tl == 0`) on an already-completed
          ;; bare Factory/Barracks/Starport commits at `'T0-survival` so a 400M 3rd CC reservation
          ;; never freezes the bare facility (`TVT_ZERO_TANK`), while reserving at `'T1-core` if < 25G!
          (define r-ths (count-equivalent-structures rdy 'command-center))
          (define commit-tier
            (if (and is-techlab? (= have-tl 0) (>= r-ths 2)) ; pro-data: >= 2 bases unlocks 50M 1st TechLab ahead of 400M 3rd CC
                'T0-survival
                'T1-core))
          (define areq-commit
            (ledger-request want-sym
                            'infra
                            commit-tier
                            'addon
                            (sc2-tech-node-min-cost anode)
                            (sc2-tech-node-gas-cost anode)
                            0
                            bare-slot
                            (tech-node-slot-duration-sec anode)
                            1
                            #f
                            'terran-addon-stoichiometry))
          (unless (ledger-try-commit! ledger areq-commit)
            (when (and allow-reserve?
                       (or (and is-techlab? (= have-tl 0))
                           (and (eq? want-sym 'starport-reactor) (= (+ have-tl have-rx) 0))))
              (define areq-res (struct-copy ledger-request areq-commit [tier 'T1-core]))
              (ledger-reserve! ledger areq-res)))))))

  (for/hasheq ([(k v) (in-hash out)]) (values k v)))

(define (run-infra-scaler! ledger input bo-front we-plan comp-mix)
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define r-upgs (macro-step-input-researched-upgrades input))

  (define posture (worker-expand-plan-posture we-plan))
  (define s-safe (worker-expand-plan-army-safety-floor we-plan))
  (define ally-sup (worker-expand-plan-ally-army-supply we-plan))
  (define handoff-active?
    (or (not (bo-front-result? bo-front))
        (bo-front-result-handoff-active? bo-front)))

  (define workers (+ (macro-step-input-mineral-harvesters input)
                     (macro-step-input-gas-harvesters input)))
  (define r-bases
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy 'nexus)]
           [else      (count-equivalent-structures rdy 'command-center)])))
  (define t-bases
    (max r-bases
         (case race
           [(Zerg)    (count-equivalent-structures tot 'hatchery)]
           [(Protoss) (count-equivalent-structures tot 'nexus)]
           [else      (count-equivalent-structures tot 'command-center)])))

  ;; 1. Multi-Facility Rush Defense Scaling (Law D):
  ;; Under `'defend-rush`, scale primary defensive production (`barracks`/`gateway`) at `>= 150M`
  ;; up to `clamp(believed_enemy_prod - 1, 2, 4)` so 2-base 7-Rax Reaper & 3-Rax Marauder floods
  ;; never overwhelm a lone 1-Gate / 1-Rax defender!
  (define owm (macro-step-input-owm input))
  (define sum
    (cond
      [(opponent-world-summary? owm) owm]
      [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
      [else #f]))
  (define sig (owm-build-control-signals owm))
  (define believed-enemy-prod
    (max (owm-control-signals-production-facility-count sig)
         (if sum (opponent-world-summary-production-facility-count sum) 0)))
  (define rush-def-target-prod
    (clamp-int (sub1 (max 3 believed-enemy-prod)) 2 4)) ; pro-data: scale 2..4 defensive Gate/Rax vs multi-prod rush
  (when (and (eq? posture 'defend-rush)
             (memq race '(Terran Protoss)))
    (define prim-sym (if (eq? race 'Terran) 'barracks 'gateway))
    (define cur-prim (count-equivalent-structures tot prim-sym))
    (define pend-prim (max 0 (- cur-prim (count-equivalent-structures rdy prim-sym))))
    (define req-min
      (cond
        [(< cur-prim 2) INFRA-RUSH-DEFENSE-2ND-MIN]
        [(< cur-prim 3) 200] ; physics: >= 200M leaves 50M defender liquidity on 3rd defensive Gate/Rax
        [else           350])) ; physics: >= 350M on 4th defensive Gate/Rax preserves ready Tank/Medivac/Immortal liquidity
    (when (and (< cur-prim rush-def-target-prod)
               (<= pend-prim 1)
               (>= (resource-ledger-avail-min ledger) req-min)
               (tech-prereqs-ready? prim-sym rdy units r-upgs))
      (define pnode (lookup-sc2-tech-node prim-sym))
      (define preq
        (ledger-request prim-sym
                        'infra
                        'T0-survival
                        'build
                        (sc2-tech-node-min-cost pnode)
                        0
                        0
                        'worker
                        0.0
                        1
                        #f
                        'rush-defense-2nd-prod))
      (ledger-try-commit! ledger preq)))

  ;; 2. Zerg Queen Scaling on `'townhall-any` (`Q* <= 8`)
  (when (and (eq? race 'Zerg)
             (> (count-equivalent-structures rdy 'spawning-pool) 0)
             (> (ledger-open-slot-count ledger 'townhall-any) 0))
    (define pro-q (inexact->exact (round (pro-target-queens-at 'Zerg enemy-race frame))))
    (define formula-q (min SC2-MAX-QUEENS-CAP (+ t-bases (min 3 r-bases))))
    (define q-star
      (if handoff-active?
          (min SC2-MAX-QUEENS-CAP (max formula-q pro-q))
          (min 3 (max 1 r-bases)))) ; pro-data: pre-handoff 1 Queen per ready Hatchery
    (define have-q (count-equivalent-units units 'queen))
    (define larva-abundant-low-min?
      (and (>= have-q 4) ; pro-data: >= 4 core inject/creep Queens already active
           (>= (ledger-open-slot-count ledger 'larva) 8) ; physics: >= 8 open Larvae waiting for minerals
           (< (resource-ledger-avail-min ledger)
              (* 75 (ledger-open-slot-count ledger 'larva))))) ; physics: 75M/Larva Roach-equivalent morph budget first
    (when (and (< have-q q-star) (not larva-abundant-low-min?))
      (define qnode (lookup-sc2-tech-node 'queen))
      (define qreq
        (ledger-request 'queen
                        'infra
                        'T2-macro
                        'train
                        (sc2-tech-node-min-cost qnode)
                        0
                        (sc2-tech-node-supply-cost qnode)
                        'townhall-any
                        (tech-node-slot-duration-sec qnode)
                        1
                        #f
                        'zerg-queen-target))
      (ledger-try-commit! ledger qreq)))

  ;; 3. Steady-State Production Facility Throughput Scaling (`N*_F`) driven by `g_infra` & bank drain
  (define goals (worker-expand-plan-goals we-plan))
  (define g-infra
    (if (goal-activations? goals) (goal-activations-infra goals) 0.50)) ; governor-param: default 0.50 infra activation
  (define r-m (resource-ledger-m-rate-sec ledger))
  (define avail-m (exact->inexact (resource-ledger-avail-min ledger)))
  (define phys-w-def (max 0 (- (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE r-bases) workers)))
  (define m-worker-sec
    (* (/ 50.0 12.0) (min (exact->inexact r-bases) (/ (exact->inexact phys-w-def) 2.5))))
  (define flush-gain (+ 0.85 (* 0.65 g-infra))) ; governor-param: neural infra gain on bank flush
  (define bank-flush-sec
    (* flush-gain
       (/ (max 0.0 (- avail-m INFRA-BANK-FLUSH-PIVOT-MIN)) INFRA-BANK-FLUSH-WINDOW-SEC)))
  (define m-combat-avail (max 0.0 (+ (- r-m m-worker-sec) bank-flush-sec)))

  (when (and handoff-active? (not (eq? posture 'defend-worker-rush)))
    (case race
      [(Terran Protoss)
       (define families
         (if (eq? race 'Terran)
             '(barracks factory starport)
             '(gateway robotics-facility stargate)))
       (define pro-prim-cap
         (if (eq? race 'Terran)
             (pro-terran-target-barracks r-bases workers sec)
             (pro-protoss-target-gateways r-bases workers sec)))
       (define prim-sym (if (eq? race 'Terran) 'barracks 'gateway))
       (define other-combat-facs
         (if (eq? race 'Terran)
             (+ (count-equivalent-structures tot 'factory)
                (count-equivalent-structures tot 'starport))
             (+ (count-equivalent-structures tot 'robotics-facility)
                (count-equivalent-structures tot 'stargate))))
       (define total-backbone-floor (* 2 (min r-bases 3))) ; pro-data: >= 2 * min(r_bases, 3) total combat facilities
       (define prim-backbone-floor
         (if (and (>= r-bases 2)
                  (or (>= workers 28) (>= avail-m 400.0))) ; pro-data: >= 2 bases & >= 28w enforces Gate/Rax backbone
             (let ([bb (max (- total-backbone-floor other-combat-facs)
                            3
                            (+ 1 (* 2 (sub1 r-bases))))]) ; pro-data: 3 on 2b, 5 on 3b, 7 on 4b, 9 on 5b
               (min pro-prim-cap
                    (if (and (>= r-bases 5) (>= workers 56)) ; pro-data: >= 8 Gates/Rax on 5+ bases at >= 56w
                        (max 8 bb)
                        bb)))
             0))
       (define prim-backbone-deficit?
         (< (count-equivalent-structures tot prim-sym) prim-backbone-floor))
       (define active-fac-drain-sec
         (for/fold ([d 0.0]) ([f (in-list families)])
           (+ d (* (exact->inexact (count-equivalent-structures tot f))
                   (single-facility-mineral-drain-sec f)))))
       (define bank-exceeds-drain?
         (or (> r-m (* 1.15 (max 3.5 active-fac-drain-sec))) ; physics: income exceeds active facility mineral burn
             (>= avail-m (* 28.0 (max 4.0 active-fac-drain-sec))))) ; physics: >= 28s unspent mineral bank vs drain
       (when (or (>= g-infra INFRA-GOAL-SCALE-FLOOR)
                 bank-exceeds-drain?
                 prim-backbone-deficit?)
         (define family-min-weights
           (for/hasheq ([f (in-list families)])
             (define fw
               (for/fold ([s 0.0]) ([(u w) (in-hash comp-mix)])
                 (define node (lookup-sc2-tech-node u))
                 (cond
                   [(and (eq? f 'gateway) (eq? u 'archon))
                    (+ s (* w (/ 100.0 32.0)))] ; physics: 2x 50M High Templar / 32s Warp Gate cycle
                   [(and node (eq? (sc2-tech-node-producer-slot node) f))
                    (define cyc-sec
                      (if (and (eq? f 'gateway) (memq 'warp-gate-research r-upgs))
                          23.0 ; physics: ~23s Warp Gate cooldown cycle
                          (max 12.0 (/ (exact->inexact (sc2-tech-node-build-frames node))
                                       SC2-FASTER-FPS))))
                    (+ s (* w (/ (exact->inexact (max 50 (sc2-tech-node-min-cost node))) cyc-sec)))]
                   [else s])))
             (values f fw)))
         (define tot-fw
           (max 1e-6 (for/fold ([s 0.0]) ([v (in-hash-values family-min-weights)]) (+ s v))))
         (define high-min-overflow?
           (>= avail-m 500.0)) ; physics: >= 500M unspent mineral float expands primary Gate/Rax sink
         (define surge-bank-flush?
           (and (>= avail-m 1800.0) ; physics: >= 1800M bank surge converts float into siege-breaker facilities
                (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY))) ; sc2-constant: < 200 max supply

         (for ([f (in-list families)])
           (define phi0 (/ (ht-fl family-min-weights f 0.0) tot-fw))
           (define comp-f-share
             (for/fold ([cs 0.0]) ([(u w) (in-hash comp-mix)])
               (define node (lookup-sc2-tech-node u))
               (cond
                 [(and (eq? f 'gateway) (eq? u 'archon)) (+ cs w)]
                 [(and node (eq? (sc2-tech-node-producer-slot node) f)) (+ cs w)]
                 [else cs])))
           ;; Redirect >= 500M mineral float into Barracks/Gateways regardless of gas bank!
           (define phi
             (if (and high-min-overflow? (memq f '(barracks gateway)))
                 (max phi0 (if surge-bank-flush? 0.85 0.75)) ; governor-param: >= 0.75..0.85 mineral-sink share under float
                 phi0))
           (define m-single (single-facility-mineral-drain-sec f))
           (define raw-n
             (inexact->exact
              (ceiling (/ (* INFRA-THROUGHPUT-HEADROOM phi m-combat-avail) m-single))))
           (define f-max
             (cond
               [(memq f '(barracks gateway)) (max pro-prim-cap (* 4 r-bases))]
               [(and (>= r-bases 4) (>= (resource-ledger-avail-gas ledger) 400)) ; pro-data: 4+ bases & >= 400G unlocks 4th tech fac
                4]
               [else (min 3 (max 2 r-bases))])) ; physics: cap Robo/Stargate/Factory/Starport at <=3 otherwise
           (define tech-fac-second-floor?
             (and (memq f '(factory robotics-facility stargate starport))
                  (>= r-bases 3) ; pro-data: >= 3 bases supports 2nd Factory/Robo/Stargate/Starport
                  (>= workers 48) ; pro-data: >= 48 workers post-3-base saturation unlocks 2nd tech facility
                  (>= sec 390.0) ; pro-data: >= 6:30 after 6m standing-army spike
                  (>= comp-f-share (if (eq? f 'starport) 0.22 0.16)) ; governor-param: >= 0.16..0.22 comp share sustains 2nd tech fac
                  (or (>= (resource-ledger-avail-gas ledger) 100) ; physics: >= 100G bank or >= 3.0 G/s inflow
                      (>= (resource-ledger-g-rate-sec ledger) 3.0))))
           (define f-min
             (cond
               [(memq f '(barracks gateway))
                (cond
                  [(> prim-backbone-floor 0) prim-backbone-floor]
                  [(> phi 0.10) 1] ; governor-param: > 0.10 comp share keeps >= 1 Gate/Rax pre-32w
                  [else 0])]
               [tech-fac-second-floor? 2]
               [else 0]))
           (define max-prim-cap (if surge-bank-flush? 16 14)) ; pro-data: <= 14..16 max primary gates/rax
           (define n-star (clamp-int raw-n f-min (min max-prim-cap f-max)))
           (define have-tot (count-equivalent-structures tot f))
           (define have-rdy (count-equivalent-structures rdy f))
           (define pend (max 0 (- have-tot have-rdy)))
           (define max-pend
             (cond
               [surge-bank-flush? 3] ; governor-param: 3 concurrent builds per family at >= 1800M surge
               [(>= avail-m INFRA-BANK-FLUSH-PIVOT-MIN) INFRA-MAX-PENDING-PER-FAMILY]
               [else 1]))
           (when (and (< have-tot n-star)
                      (< pend max-pend)
                      (tech-prereqs-ready? f rdy units r-upgs))
             (define fnode (lookup-sc2-tech-node f))
             ;; Preserve >= 150G gas liquidity on 2 bases (`econ-14`), relaxing to +100G on 3+ base 2nd tech fac
             (define gas-cost (sc2-tech-node-gas-cost fnode))
             (define has-open-high-gas-slot?
               (> (+ (ledger-open-slot-count ledger 'factory-techlab)
                     (ledger-open-slot-count ledger 'starport-techlab)
                     (ledger-open-slot-count ledger 'robotics-facility)
                     (ledger-open-slot-count ledger 'stargate))
                  0))
             (define req-gas-buf
               (cond
                 [surge-bank-flush? 50] ; physics: >= 1800M bank surge needs minimal 50G buffer
                 [(and (>= r-bases 3) (= have-tot 1) tech-fac-second-floor?) 100] ; physics: 100G buffer unlocks 2nd Fac/Robo on 3b
                 [else 150])) ; physics: 150G reserve keeps ready 2-base TechLab/Stargate fed
             (define gas-liquidity-ok?
               (or (= gas-cost 0)
                   (and (= have-tot 0) (not has-open-high-gas-slot?))
                   (>= (resource-ledger-avail-gas ledger) (+ gas-cost req-gas-buf))))
             (define starved-prim-backbone?
               (and (memq f '(barracks gateway))
                    (< have-tot f-min))) ; pro-data: recover primary Gate/Rax backbone up to f-min without Robo/Fac lock
             (define min-liquidity-ok?
               (or (= have-tot 0)
                   starved-prim-backbone?
                   (not has-open-high-gas-slot?)
                   (< (resource-ledger-avail-gas ledger) 100) ; physics: < 100G means high-gas slot is gas-waiting anyway
                   (>= (resource-ledger-avail-min ledger)
                       (+ (sc2-tech-node-min-cost fnode) 150)))) ; physics: 150M reserve keeps ready Siege Tank/Immortal slot fed
             (when (and gas-liquidity-ok? min-liquidity-ok?)
               (define tier (if (> bank-flush-sec 6.0) 'T2-macro 'T2-macro))
               (define freq
                 (ledger-request f
                                 'infra
                                 tier
                                 'build
                                 (sc2-tech-node-min-cost fnode)
                                 gas-cost
                                 0
                                 'worker
                                 0.0
                                 1
                                 #f
                                 'facility-throughput-scale))
               (unless (ledger-try-commit! ledger freq)
                 ;; Law D: Reserve missing backbone `gateway`/`barracks` at `'T1-core` (`<= 15s`)
                 ;; when `have_tot < prim_backbone_floor` or `(avail_gas >= 400 & open_slots == 0)`
                 ;; so mineral filler never starves 150M Gateways/Barracks while gas floats!
                 (define want-backbone-res?
                   (and (memq f '(barracks gateway))
                        (= pend 0)
                        (<= (length (resource-ledger-reservations ledger)) 1)
                        (not (memq posture '(defend-worker-rush defend-rush)))
                        (or (< have-tot prim-backbone-floor)
                            (and (>= (resource-ledger-avail-gas ledger) 400) ; physics: >= 400G float with 0 open primary slots
                                 (= (ledger-open-slot-count ledger f) 0)))
                        (<= (/ (max 0.0 (- (exact->inexact (sc2-tech-node-min-cost fnode))
                                           (exact->inexact (resource-ledger-avail-min ledger))))
                               (max 4.0 r-m))
                            INFRA-BACKBONE-RESERVE-SEC)))
                 (when want-backbone-res?
                   (ledger-reserve! ledger (struct-copy ledger-request freq [tier 'T1-core]))))))))]

      [(Zerg)
       ;; Zerg Macro Hatchery when `g_infra >= 0.45` or mineral bank/income exceeds Hatchery Larva spending rate
       (define n-h (max 1 (count-equivalent-structures tot 'hatchery)))
       (define queens (count-equivalent-units units 'queen))
       (define larva-sec
         (+ (* (exact->inexact n-h) (/ 1.0 11.0))
            (* (exact->inexact (min n-h queens)) (/ 3.0 29.0))))
       (define larva-min-cap-sec (* larva-sec 70.0)) ; physics: ~70M average mineral spend per Larva
       (define pend-h (max 0 (- n-h (count-equivalent-structures rdy 'hatchery))))
       (define droning-saturated?
         (or (>= workers (- (worker-expand-plan-worker-target we-plan) 3)) ; pro-data: <= 3w from target before Macro Hatch
             (>= (resource-ledger-avail-min ledger) 750))) ; physics: >= 750M bank overrides droning hold
       (when (and (>= (resource-ledger-avail-min ledger) INFRA-ZERG-MACRO-HATCH-MIN)
                  droning-saturated?
                  (< pend-h 2)
                  (or (and (>= g-infra INFRA-GOAL-SCALE-FLOOR)
                           (> (+ r-m bank-flush-sec) (* 1.08 larva-min-cap-sec))) ; governor-param: 1.08x overflow under neural infra signal
                      (> (+ r-m bank-flush-sec) (* INFRA-ZERG-LARVA-OVERFLOW larva-min-cap-sec))
                      (and (>= (resource-ledger-avail-min ledger) INFRA-ZERG-BANK-STARVED-MIN)
                           (<= (ledger-open-slot-count ledger 'larva) 3)))) ; physics: <= 3 open Larvae at >= 650M bank
         (define hnode (lookup-sc2-tech-node 'hatchery))
         (define hreq
           (ledger-request 'hatchery
                           'infra
                           'T2-macro
                           'build
                           (sc2-tech-node-min-cost hnode)
                           0
                           0
                           'worker
                           0.0
                           1
                           #f
                           'zerg-macro-hatchery))
         (ledger-try-commit! ledger hreq))]))

  ;; 4. Upgrade Bay Scaling (`1` bay at >= 28w & 2b; `2` bays at >= 42w P/T or >= 50w Zerg;
  ;;    mature >= 3-base / >= 42w economy maintains bays even during midgame `defend-rush` standoffs!)
  (define mature-bay-under-pressure?
    (and (eq? posture 'defend-rush)
         (>= r-bases 3) ; pro-data: >= 3 ready bases sustains upgrade bay progression
         (>= workers INFRA-DUAL-BAY-MIN-WORKERS)
         (>= ally-sup 10.0))) ; physics: >= 10 standing army supply active
  (when (and handoff-active?
             (not (eq? posture 'defend-worker-rush))
             (or (not (eq? posture 'defend-rush)) mature-bay-under-pressure?)
             (>= r-bases 2)
             (>= workers INFRA-SINGLE-BAY-MIN-WORKERS))
    (define g-upg-bay
      (if (goal-activations? goals) (goal-activations-upgrades goals) 0.45)) ; governor-param: default 0.45 upgrade activation
    (define safe? (or (>= ally-sup (* 0.65 s-safe)) (>= workers INFRA-DUAL-BAY-MATURE-W))) ; governor-param: >= 0.65x s-safe or 50w
    (define pro-bays (pro-desired-upgrade-bays race r-bases workers #:threat-covered? safe?))
    (define dual-bay-min-w
      (if (eq? race 'Zerg) INFRA-DUAL-BAY-MATURE-W INFRA-DUAL-BAY-MIN-WORKERS))
    (define want-bays
      (if (and (>= r-bases 3) (>= workers dual-bay-min-w) safe?)
          (max 2 pro-bays)
          1))
    (define bay-sym
      (case race
        [(Zerg)    'evolution-chamber]
        [(Protoss) 'forge]
        [else
         (define mech-w (+ (ht-fl comp-mix 'siege-tank 0.0)
                           (ht-fl comp-mix 'thor 0.0)
                           (ht-fl comp-mix 'hellbat 0.0)
                           (ht-fl comp-mix 'viking-fighter 0.0)
                           (ht-fl comp-mix 'battlecruiser 0.0)))
         (if (> mech-w 0.55) 'armory 'engineering-bay)]))
    (define same-step-bays
      (for/sum ([r (in-list (ledger-committed-requests ledger))]
                #:when (eq? (ledger-request-id r) bay-sym))
        (ledger-request-count r)))
    (define have-bays (+ (count-equivalent-structures tot bay-sym) same-step-bays))
    (define eff-want-bays
      (if (= (count-equivalent-structures rdy bay-sym) 0)
          1 ; physics: finish 1st upgrade bay before starting a 2nd bay
          (min 2 want-bays)))
    (define hold-min-for-ready-tank?
      (or (and (> (ledger-open-slot-count ledger 'factory-techlab) 0)
               (>= (resource-ledger-avail-gas ledger) 125) ; physics: 125G ready in hand for Siege Tank
               (= (count-equivalent-units units 'siege-tank) 0) ; pro-data: unlock 1st Siege Tank before extra bay mineral drain
               (< (resource-ledger-avail-min ledger) 275)) ; physics: 125M bay + 150M Siege Tank mineral floor
          (and (> (ledger-open-slot-count ledger 'stargate) 0)
               (>= (resource-ledger-avail-gas ledger) 150) ; physics: 150..175G ready in hand for VoidRay/Tempest
               (>= (+ (ht-fl comp-mix 'tempest 0.0)
                      (ht-fl comp-mix 'void-ray 0.0)
                      (ht-fl comp-mix 'carrier 0.0))
                   0.20) ; governor-param: >= 0.20 Stargate AA share protects 1st capital-air counter
               (= (+ (count-equivalent-units units 'tempest)
                     (count-equivalent-units units 'void-ray)
                     (count-equivalent-units units 'carrier))
                  0)
               (< (resource-ledger-avail-min ledger) 400)))) ; physics: 150M Forge + 250M Tempest/VoidRay mineral floor
    (when (and (< have-bays eff-want-bays)
               (not hold-min-for-ready-tank?)
               (tech-prereqs-ready? bay-sym rdy units r-upgs))
      (define bnode (lookup-sc2-tech-node bay-sym))
      (define first-bay-overdue?
        (and (= have-bays 0)
             (>= r-bases 3) ; pro-data: >= 3 bases overdue 1st Evo/EBay/Forge guard
             (>= workers 48) ; pro-data: >= 48w mature 3-base economy
             (>= sec 500.0) ; pro-data: >= 8:20 overdue 0-bay catchup (#5172076 ZvT fix)
             (>= g-upg-bay 0.35))) ; governor-param: >= 0.35 neural upgrade activation
      (define b-tier (if first-bay-overdue? 'T1-core 'T2-macro))
      (define breq
        (ledger-request bay-sym
                        'infra
                        b-tier
                        'build
                        (sc2-tech-node-min-cost bnode)
                        (sc2-tech-node-gas-cost bnode)
                        0
                        'worker
                        0.0
                        1
                        #f
                        'upgrade-bay-scaling))
      (unless (ledger-try-commit! ledger breq)
        (when (and first-bay-overdue?
                   (not (eq? posture 'defend-rush))
                   (<= (length (resource-ledger-reservations ledger)) 1))
          (ledger-reserve! ledger breq)))))

  ;; 5. Terran Addon Stoichiometry
  (if (eq? race 'Terran)
      (plan-terran-addons! ledger input comp-mix handoff-active?)
      (hasheq)))
