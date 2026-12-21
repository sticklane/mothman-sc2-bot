#lang racket/base

;; =============================================================================
;; Stage 2 Controller: Declarative Build-Order Executor (`lib/macro/bo-executor.rkt`)
;;
;; Consumes Layer 1 `builds/{schema,registry,evaluator}.rkt`:
;;   1. Tracks monotonic cumulative `produced-units` so `'produced-or-retire`
;;      scouts (Reapers, Adepts, Oracles) never block tech if lost.
;;   2. Synthesizes pure `bo-eval-world` and `bo-scout-signals` from Layer 1
;;      `frame-perception` and Layer 1.5 `opponent-world-model`.
;;   3. Evaluates `evaluate-bo-step-front`, self-heals destroyed prerequisites
;;      via `resolve-prereq-chain`, commits or reserves frontier steps in
;;      `resource-ledger`, and hands off cleanly once `handoff-active?` latches.
;; =============================================================================

(require racket/list
         racket/math
         "../../builds/schema.rkt"
         "../../builds/registry.rkt"
         "../../builds/evaluator.rkt"
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         "../plan/pro-curves.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "reaper-defense.rkt"
         (only-in "supply-governor.rkt" natural-covers-pool-defense?)
         "resource-ledger.rkt")

(provide (struct-out bo-exec-outcome)
         BO-HOME-THREAT-VAL-34
         BO-HOME-THREAT-VAL-18
         fp-home-threat-values
         fp-inner-home-threat-values
         fp-in-progress-th-morph-counts
         dedup-in-progress-th-morph-bldgs
         verified-proxy-or-missing-prod?
         verified-enemy-stopped-expanding?
         update-monotonic-produced-units!
         build-bo-eval-world-and-scouts
         playbook-owns-pre16-supply?
         opening-supply-walk-placement
         opening-supply-walk-due?
         opening-hatchery-walk-due?
         opening-gateway-walk-target
         opening-builder-needs-move?
         reaper-expand-window?
         zerg-reaper-defense-count
         run-bo-executor!)

(define (zerg-reaper-defense-count sum fp barracks forecast)
  ;; On a confirmed expansion with one Barracks, a single scout can
  ;; inflate the production forecast for minutes. Wait for corroboration
  ;; before spending emergency reserves. Retain early warning in fog.
  (define seen
    (max (if (frame-perception? fp) (fp-enemy-count fp 'reaper) 0)
         (if sum (hash-ref (opponent-world-summary-known-unit-counts sum) 'reaper 0) 0)))
  (if (and sum (>= (opponent-world-summary-confirmed-bases sum) 2)
           (< barracks 2) (< seen 2)) ; pro-data: multi-Reaper or multi-Barracks pressure
      seen
      (max seen forecast)))

(define BO-PROXY-FLOOR-THRESH      0.55)  ; pro-data: >= 0.55 OWM proxy posterior triggers anti-proxy branch
(define BO-EARLY-POOL-MAX-FRAME    3800)  ; pro-data: <= 2:50 early Zergling sighting marks early pool
(define BO-EARLY-POOL-DEFENSE-END 4500) ; pro-data: defend a confirmed early pool through 3:20
(define BO-EARLY-POOL-2BASE-MAX-FR 2800)  ; pro-data: <= 2:05 (2800f) >= 4 Lings on 2 bases precedes standard 17-Pool
(define BO-EARLY-POOL-2BASE-FLOOD  10)    ; pro-data: >= 10 Zerglings <= 2:50 on 2 bases confirms Speedling flood
(define BO-CANNON-RUSH-MAX-FRAME   4500)  ; pro-data: <= 3:20 enemy Pylon/Cannon/Bunker near home marks rush
(define BO-ALLIN-DETECT-MIN-FRAME  2576)  ; pro-data: >= 115s (1:55) multi-facility / 1-base rush window
(define BO-EARLY-111-MAX-FRAME     3808)  ; pro-data: < 170s (2:50) >= 3 prod on 2 bases precedes normal 1-1-1
(define BO-EARLY-ATTACK-MAX-FRAME  5376)  ; pro-data: <= 4:00 multi-unit early attack confirmation window
(define BO-CHEESE-REC-HANDOFF-FR   5376)  ; pro-data: >= 4:00 post-prereq cheese recovery hands off to macro
(define BO-CHEESE-DEFLECT-HOLD-SEC 45.0)  ; pro-data: >= 45s after cheese hit-min-sec checks deflection deficit
(define BO-CHEESE-DEFLECT-NET-W    10.0)  ; physics: >= 10 net uncompensated worker deficit marks deflected cheese
(define BO-VC-PRE-SPAWN-STALL-FR   3024)  ; pro-data: >= 2:15 (3024f) vc pre-spawn proxy-stall / home-invasion bailout
(define BO-VC-PRE-SPAWN-PROXY-GRACE-FR 3584) ; pro-data: >= 2:40 (3584f = 3024 + 560f) extended stall grace when proxy foundation warping/ready & 0 home breach
(define BO-VC-PROXY-DISPATCH-MAX-S 90.0)  ; pro-data: <= 90.0s dispatch distinguishes early proxy from late Nydus timing
(define BO-VC-HOME-INVADE-MIN-CNT  2)     ; physics: >= 2 enemy combat units inside Main/Natural perimeter = real invasion
(define BO-VC-PZ-ZERO-DMG-BAIL-FR  3360)  ; pro-data: >= 2:30 (3360f) vc Protoss/Zerg zero-damage stabilized-opponent bailout
(define BO-VC-PZ-BAILOUT-TRADE-FR  5040)  ; pro-data: >= 3:45 (5040f) vc Protoss/Zerg post-contact bailout horizon
(define BO-VC-PZ-BAILOUT-HARD-FR   5712)  ; pro-data: >= 4:15 (5712f) vc Protoss/Zerg unconditional macro graduation horizon
(define BO-VC-T-BAILOUT-TRADE-FR   3696)  ; pro-data: >= 2:45 (3696f) vc Terran post-contact/stabilized bailout horizon
(define BO-VC-T-BAILOUT-HARD-FR    4368)  ; pro-data: >= 3:15 (4368f) vc Terran unconditional macro graduation horizon
(define BO-VC-PZ-DYING-MAX-W       12.0)  ; physics: < 12 enemy workers on <= 1 base marks dying opponent
(define BO-VC-PZ-WIPE-RATIO        1.60)  ; pro-data: >= 1.60x decisive army/trade dominance threshold
(define BO-EARLY-ATTACK-MIN-VAL    200.0) ; physics: >= 200.0 visible enemy army value = real multi-unit attack
(define BO-EARLY-RUSH-UNIT-MAX-FR  5040)  ; pro-data: <= 3:45 (5040f) early tech/raider rush unit arrival window
(define BO-LATE-SCOUT-RETIRE-FRAME 3360)  ; pro-data: >= 2:30 retire unproduced opening Reaper under attack
(define BO-BREACH-CONTESTED-RATIO  0.85)  ; governor-param: >= 0.85x defender value inside 26t = contested breach
(define BO-BREACH-MIN-DEFENDER-VAL 100.0) ; physics: 100.0 (2 Marines / 1 Zealot) minimum defender floor
(define BO-HOME-THREAT-VAL-34      175.0) ; physics: >= 175.0 enemy combat value within 34t = real home threat
(define BO-HOME-THREAT-VAL-18      100.0) ; physics: >= 100.0 enemy combat value within 18t = mineral-line poke
(define BO-HOME-PERIM-34-SQ        1156.0); physics: 34.0t^2 outer home combat-threat radius squared
(define BO-HOME-PERIM-18-SQ        324.0) ; physics: 18.0t^2 inner mineral-line / TH threat radius squared
(define BO-CROSS-MAP-TH-RADIUS-SQ  3025.0); physics: 55.0t^2 half-map threat perimeter around allied TownHalls
(define BO-PT-1BASE-PAD-CONFIRM-FR 3360)  ; pro-data: >= 2:30 (3360f) P/T 1-base empty-nat confirm after HG CC/2-Gate FE
(define BO-PAD-CLEAR-FRESH-FRAMES  1680)  ; physics: 75s fresh pad-clear verification horizon at 22.4 fps
(define BO-ZERG-EARLY-RW-MAX-FRAME 4368)  ; pro-data: <= 3:15 (195s) early Zerg Roach Warren start window
(define BO-ZERG-EARLY-ROACH-MAX-FR 6048)  ; pro-data: <= 4:30 (270s) Roach/Ravager sighting proves <= 200s Roach Warren
(define BO-ZERG-FLOOD-MIN-FRAME    5712)  ; pro-data: >= 4:15 (255s) cut-economy Zerg flood detection onset
(define BO-ZERG-FLOOD-MAX-FRAME    7392)  ; pro-data: <= 5:30 (330s) Zerg Roach-Speedling flood horizon
(define BO-ZERG-FLOOD-MAX-DRONES   38)    ; pro-data: < 38 believed Drones at 4:15..5:30 signals cut-economy flood
(define BO-ZERG-FLOOD-ARMY-VAL     700.0) ; physics: >= 700.0 believed enemy army value pre-5:30 with early Roach/Speedling flood
(define BO-PROXY-RAX-FALLBACK-FR   336)   ; pro-data: >= 15.0s (336f @ 22.4fps) proxy Barracks stall falls back to home placement
(define BO-ST-ZERG-EARLY-RW-HT     (make-weak-hasheq))
(define BO-ST-FIRST-STEP-FR-HT     (make-weak-hasheq))
(define BO-ST-CHEESE-GRADUATED-HT  (make-weak-hasheq))
(define BO-ST-PROXY-RAX-WAIT-HT    (make-weak-hasheq))

(define BO-BREACH-COMBAT-UNIT-SYMS
  '(marine marauder hellion cyclone siege-tank widow-mine viking-fighter viking
    zealot stalker adept sentry immortal
    zergling baneling roach ravager hydralisk queen))

(define BO-BREACH-DEFENSE-STRUCT-SYMS
  '(bunker shield-battery photon-cannon spine-crawler spore-crawler missile-turret))

(define BO-BREACH-SUPPLY-SYMS
  '(supply-depot pylon overlord))

(define BO-BREACH-CORE-PREREQ-SYMS
  '(spawning-pool roach-warren baneling-nest extractor
    cybernetics-core gateway robotics-facility warp-gate-research assimilator
    barracks factory barracks-reactor barracks-techlab factory-techlab
    stimpack combat-shield concussive-shells refinery))

(define (breach-essential-sym? sym)
  (not (not (or (memq sym BO-BREACH-COMBAT-UNIT-SYMS)
                (memq sym BO-BREACH-DEFENSE-STRUCT-SYMS)
                (memq sym BO-BREACH-SUPPLY-SYMS)
                (memq sym BO-BREACH-CORE-PREREQ-SYMS)))))

(struct bo-exec-outcome
  (front-result          ;; bo-front-result
   directives-by-sym     ;; Immutable-HashTable: Symbol -> bo-directives
   swap-orders           ;; (Listof macro-order)
   repaired-prereqs)     ;; (Listof Symbol)
  #:transparent)

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

;; Monotonically updates `macro-engine-state-produced-units` from unit count deltas
;; and optional explicit `produced-unit-counts`.
(define (update-monotonic-produced-units! st input)
  (define prod-ht (macro-engine-state-produced-units st))
  (define prev-ht (macro-engine-state-prev-unit-counts st))
  (define cur-ht (if (hash? (macro-step-input-unit-counts input))
                     (macro-step-input-unit-counts input)
                     (hasheq)))
  (define explicit-prod (macro-step-input-produced-unit-counts input))

  (when (hash? explicit-prod)
    (for ([(k v) (in-hash explicit-prod)])
      (when (and (symbol? k) (real? v))
        (define iv (max 0 (inexact->exact (floor v))))
        (when (> iv (hash-ref prod-ht k 0))
          (hash-set! prod-ht k iv)))))

  (for ([(k raw-cur) (in-hash cur-ht)])
    (when (and (symbol? k) (real? raw-cur))
      (define cur (max 0 (inexact->exact (floor raw-cur))))
      (define prev (ht-int prev-ht k 0))
      (define delta (max 0 (- cur prev)))
      (define next-prod (max cur (+ (hash-ref prod-ht k 0) delta)))
      (hash-set! prod-ht k next-prod)))

  (set-macro-engine-state-prev-unit-counts!
   st
   (for/hasheq ([(k v) (in-hash cur-ht)]
                #:when (and (symbol? k) (real? v)))
     (values k (max 0 (inexact->exact (floor v))))))
  (for/hasheq ([(k v) (in-hash prod-ht)])
    (values k v)))

(define (resolve-owm-summary owm)
  (cond
    [(opponent-world-summary? owm) owm]
    [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
    [else #f]))

(define BO-OBS-PROD-SYMS
  (hasheq 'barracks #t 'factory #t 'starport #t
          'gateway #t 'warp-gate #t 'robotics-facility #t 'stargate #t
          'roach-warren #t 'baneling-nest #t 'hydralisk-den #t 'spire #t 'greater-spire #t))

(define BO-INNER-HOME-CLUSTER-SQ   1444.0); physics: 38.0t^2 Main/Natural/3rd inner home base cluster radius squared

;; Resolves inner home TownHall points (`<= 3` bases -> all owned THs; `>= 4` bases -> THs within `<= 38t` of Main).
(define (resolve-inner-home-th-pts fp anchors-xy)
  (define th-recs
    (filter-map
     (lambda (th)
       (and (hash? th)
            (real? (hash-ref th 'x #f))
            (real? (hash-ref th 'y #f))
            (let ([raw-t (or (hash-ref th 'id #f) (hash-ref th 'tag 0))])
              (vector (if (exact-integer? raw-t) raw-t 0)
                      (exact->inexact (hash-ref th 'x))
                      (exact->inexact (hash-ref th 'y))))))
     (frame-perception-ally-ths fp)))
  (cond
    [(null? th-recs) '()]
    [(<= (length th-recs) 3) ; pro-data: <= 3 owned bases are all inner/midgame home bases
     (for/list ([r (in-list th-recs)]) (cons (vector-ref r 1) (vector-ref r 2)))]
    [else
     (define anchor-main
       (and (hash? anchors-xy)
            (let ([mp (or (hash-ref anchors-xy 'main #f) (hash-ref anchors-xy 'base #f))])
              (and (pair? mp) (real? (car mp)) (real? (cdr mp))
                   (cons (exact->inexact (car mp)) (exact->inexact (cdr mp)))))))
     (define main-pt
       (or anchor-main
           (let ([pos-tagged (filter (lambda (r) (> (vector-ref r 0) 0)) th-recs)])
             (if (pair? pos-tagged)
                 (let ([mrec (argmin (lambda (r) (vector-ref r 0)) pos-tagged)])
                   (cons (vector-ref mrec 1) (vector-ref mrec 2)))
                 (cons (vector-ref (car th-recs) 1) (vector-ref (car th-recs) 2))))))
     (define mx (car main-pt))
     (define my (cdr main-pt))
     (define within-38
       (for/list ([r (in-list th-recs)]
                  #:when (<= (+ (sqr (- (vector-ref r 1) mx))
                                (sqr (- (vector-ref r 2) my)))
                             BO-INNER-HOME-CLUSTER-SQ))
         (cons (vector-ref r 1) (vector-ref r 2))))
     (if (pair? within-38)
         within-38
         (map (lambda (r) (cons (vector-ref r 1) (vector-ref r 2)))
              (take (sort th-recs < #:key (lambda (r) (+ (sqr (- (vector-ref r 1) mx)) (sqr (- (vector-ref r 2) my)))))
                    (min 3 (length th-recs)))))])) ; physics: <= 3 nearest surviving bases if original Main cluster wiped

;; Computes `(values val-34 val-18 sup-34 real-home-threat?)` around inner owned TownHalls.
;; Requires real combat threat (`>= 175.0` within 34t, OR `>= 100.0` within 18t, OR worker rush).
(define (fp-inner-home-threat-values fp [anchors-xy #f])
  (if (not (frame-perception? fp))
      (values 0.0 0.0 0.0 #f)
      (let* ([ts (frame-perception-threat-summary fp)]
             [worker-rush? (and ts (threat-summary-worker-rush? ts))]
             [proxy-near? (and ts (threat-summary-proxy? ts))])
        (if (and (not (fp-enemy-near-th-38? fp))
                 (not worker-rush?)
                 (not proxy-near?))
            (values 0.0 0.0 0.0 #f)
            (let ([th-pts (resolve-inner-home-th-pts fp anchors-xy)])
              (if (null? th-pts)
                  (values 0.0 0.0 0.0 #f)
                  (let* ([grid (frame-perception-enemy-all-grid fp)]
                         [entries (spatial-grid-entries grid)]
                         [n (spatial-grid-count grid)]
                         [val-34 (if worker-rush? 250.0 0.0)] ; physics: >= 5 rushing workers >= 250 val
                         [val-18 0.0]
                         [sup-34 (if worker-rush? 5.0 0.0)])  ; physics: >= 5 rushing workers >= 5 supply
                    (for ([i (in-range n)])
                      (define e (vector-ref entries i))
                      (define combat-unit? (fp-entry-combat? e))
                      (define rush-bldg?
                        (and (fp-entry-bldg? e)
                             (memq (fp-entry-sym e)
                                   '(photon-cannon bunker spine-crawler planetary-fortress nydus-canal))))
                      (when (or combat-unit? rush-bldg?)
                        (define ex (fp-entry-x e))
                        (define ey (fp-entry-y e))
                        (define min-d2
                          (for/fold ([best +inf.0]) ([pt (in-list th-pts)])
                            (define dx (- ex (car pt)))
                            (define dy (- ey (cdr pt)))
                            (min best (+ (* dx dx) (* dy dy)))))
                        (when (<= min-d2 BO-HOME-PERIM-34-SQ)
                          (define v (if rush-bldg?
                                        (max BO-HOME-THREAT-VAL-34 (fp-entry-val e))
                                        (fp-entry-val e)))
                          (define s (if rush-bldg? 3.0 (max 0.5 (fp-entry-sup e)))) ; physics: rush structure ~3 supply equiv
                          (set! val-34 (+ val-34 v))
                          (set! sup-34 (+ sup-34 s))
                          (when (<= min-d2 BO-HOME-PERIM-18-SQ)
                            (set! val-18 (+ val-18 v))))))
                    (define real-threat?
                      (or worker-rush?
                          (>= val-34 BO-HOME-THREAT-VAL-34)
                          (>= val-18 BO-HOME-THREAT-VAL-18)))
                    (values val-34 val-18 sup-34 real-threat?))))))))

(define (fp-home-threat-values fp)
  (fp-inner-home-threat-values fp #f))

(define (hall-distance2 e pt)
  (+ (sqr (- (fp-entry-x e) (car pt))) (sqr (- (fp-entry-y e) (cdr pt)))))

;; Count each intruder once even where the bases' perimeters overlap.
;; Retain the entry for a lone scout so we can check its nearest base.
(define (inner-home-intruders fp th-pts)
  (cond
    [(null? th-pts) (values 0 #f)]
    [else
     (define grid (frame-perception-enemy-all-grid fp))
     (define entries (spatial-grid-entries grid))
     (for/fold ([count 0] [lone #f]) ([i (in-range (spatial-grid-count grid))])
       (define e (vector-ref entries i))
       (if (and (fp-entry-combat? e)
                (for/or ([pt (in-list th-pts)])
                  (<= (hall-distance2 e pt) BO-HOME-PERIM-34-SQ)))
           (values (add1 count) (and (zero? count) e))
           (values count lone)))]))

;; A single Phoenix cannot shoot the Hatchery or the ground attack.
;; Leave it to local anti-air even when its hallucination status is unknown.
(define (covered-phoenix-at-home? fp th-pts e home-value)
  (and e (eq? (fp-entry-sym e) 'phoenix)
       (= home-value (fp-entry-val e)) ; No additional worker rush or siege structure.
       (let ([pt (argmin (lambda (p) (hall-distance2 e p)) th-pts)])
         (fp-grid-ormap-within
          (frame-perception-ally-all-grid fp) (car pt) (cdr pt)
          (hash-ref (sc2-unit-combat-stats 'queen) 'air-range)
          (lambda (unit d2)
            (define sym (fp-entry-sym unit))
            (and (memq sym '(queen spore-crawler))
                 (fp-entry-ready-ally? unit)
                 (<= d2 (sqr (hash-ref (sc2-unit-combat-stats sym) 'air-range)))))))))

(define (attack-reached-base? fp anchors)
  ;; Match the runtime arrival check. A scouting Overlord seeing defenders
  ;; tells us nothing about how the ground attack traded.
  (and (frame-perception? fp)
       (let ()
         (define (reached? x y)
           (and (real? x) (real? y)
                (fp-grid-ormap-within
                 (frame-perception-ally-all-grid fp)
                 (exact->inexact x) (exact->inexact y) 26.0 ; physics: main or natural attack zone
                 (lambda (e _d2) (fp-entry-combat? e))
                 #:include-bldgs? #f)))
         (or (and (hash? anchors)
                  (for/or ([key '(enemy-main enemy-natural)])
                    (define pt (hash-ref anchors key #f))
                    (and (pair? pt) (reached? (car pt) (cdr pt)))))
             (for/or ([th (in-list (frame-perception-enemy-ths fp))])
               (reached? (hash-ref th 'x #f) (hash-ref th 'y #f)))))))

;; Count only the force available at the last base. A squad on
;; the far side of the map cannot cover a new expansion during a breach.
(define (outnumbered-at-hall? fp pt)
  (define x (car pt))
  (define y (cdr pt))
  (define radius 26.0) ; physics: same perimeter as the early ramp defense check
  (define pressure (fp-combat-supply-within fp x y radius #t))
  (and (>= pressure 6.0) ; physics: three Zealots or equivalent
       (let ([defenders 0.0])
         (fp-grid-for-each-within
          (frame-perception-ally-all-grid fp) x y radius
          (lambda (e _d2)
            (when (fp-entry-ready-ally? e)
              (cond
                [(fp-entry-combat? e)
                 (set! defenders (+ defenders (fp-entry-sup e)))]
                [(memq (fp-entry-sym e) '(photon-cannon spine-crawler bunker planetary-fortress))
                 ;; Same supply credit as a static threat in fp-inner-home-threat-values.
                 (set! defenders (+ defenders 3.0))]))) ; physics: one defensive emplacement
          #:include-bldgs? #t)
         (< defenders (* BO-BREACH-CONTESTED-RATIO pressure)))))

;; Counts distinct live allied combat units (excluding workers & structures) inside `34.0t` of home TownHalls.
(define (fp-inner-home-ally-combat-count fp [anchors-xy #f])
  (if (not (frame-perception? fp))
      0
      (let ([th-pts (resolve-inner-home-th-pts fp anchors-xy)])
        (if (null? th-pts)
            0
            (let* ([grid (frame-perception-ally-all-grid fp)]
                   [entries (spatial-grid-entries grid)]
                   [n (spatial-grid-count grid)])
              (for/sum ([i (in-range n)])
                (define e (vector-ref entries i))
                (if (and (fp-entry-combat? e)
                         (not (fp-entry-bldg? e))
                         (let ([ax (fp-entry-x e)]
                               [ay (fp-entry-y e)])
                           (for/or ([pt (in-list th-pts)])
                             (<= (+ (sqr (- ax (car pt))) (sqr (- ay (cdr pt))))
                                 BO-HOME-PERIM-34-SQ))))
                    1
                    0)))))))

;; Splits allied structures of `sym` into `(values home-cnt proxy-cnt)` using `32.0t` home Main/Natural radius.
(define (fp-home-and-proxy-bldg-counts fp sym [anchors-xy #f] #:accept? [accept? #f])
  (if (not (frame-perception? fp))
      (values 0 0)
      (let* ([th-pts (resolve-inner-home-th-pts fp anchors-xy)]
             [nat-pt (and (hash? anchors-xy)
                          (let ([np (hash-ref anchors-xy 'natural #f)])
                            (and (pair? np) (real? (car np)) (real? (cdr np))
                                 (cons (exact->inexact (car np)) (exact->inexact (cdr np))))))]
             [home-pts (if nat-pt (cons nat-pt th-pts) th-pts)]
             [grid (frame-perception-ally-all-grid fp)]
             [entries (spatial-grid-entries grid)]
             [n (spatial-grid-count grid)])
        (for/fold ([hcnt 0] [pcnt 0]) ([i (in-range n)])
          (define e (vector-ref entries i))
          (if (and (fp-entry-bldg? e) (eq? (fp-entry-sym e) sym)
                   (or (not accept?) (accept? (fp-entry-unit e))))
              (let ([ex (fp-entry-x e)] [ey (fp-entry-y e)])
                (if (or (null? home-pts)
                        (for/or ([pt (in-list home-pts)])
                          (<= (+ (sqr (- ex (car pt))) (sqr (- ey (cdr pt)))) 1024.0))) ; physics: 32.0t^2 home perimeter
                    (values (add1 hcnt) pcnt)
                    (values hcnt (add1 pcnt))))
              (values hcnt pcnt))))))

(define (proxy-hit-grace-end hit-sec)
  (SC2-SECONDS->FRAMES (+ hit-sec 20.0))) ; pro-data: existing post-hit production window

;; A home Gateway, a builder in transit or an unpowered facility cannot
;; deliver the planned unit at the proxy. Count the actual producer only.
(define (forward-producer-started? fp anchors cm unit)
  (define node (and unit (lookup-sc2-tech-node unit)))
  (define producer (and node (sc2-tech-node-producer-slot node)))
  (and producer
       (memq producer (bo-cheese-meta-proxy-buildings cm))
       (let-values ([(home forward)
                     (fp-home-and-proxy-bldg-counts
                      fp producer anchors
                      #:accept? (lambda (b)
                                  (and (not (hash-ref b 'in-transit? #f))
                                       (positive? (hash-ref b 'build-progress 1.0))
                                       (hash-ref b 'powered? (hash-ref b 'is-powered #t)))))])
         (positive? forward))))

;; Resolves forward proxy / enemy-natural Bunker placement point strictly away from own Main CC (`> 28.0t`).
(define (resolve-terran-proxy-bunker-xy anchors)
  (define (get-pt k)
    (and (hash? anchors)
         (let ([p (hash-ref anchors k #f)])
           (and (pair? p) (real? (car p)) (real? (cdr p))
                (cons (exact->inexact (car p)) (exact->inexact (cdr p)))))))
  (define main-pt (get-pt 'main))
  (define pxy-pt (get-pt 'proxy))
  (define enat-pt (get-pt 'enemy-natural))
  (define emain-pt (or (get-pt 'enemy-main) (get-pt 'enemy)))
  (define (far-from-main? pt)
    (and pt
         (or (not main-pt)
             (> (+ (sqr (- (car pt) (car main-pt))) (sqr (- (cdr pt) (cdr main-pt)))) 784.0)))) ; physics: >28.0t^2 from own Main CC
  (define fwd-cand
    (cond
      [(and enat-pt pxy-pt)
       (define dx (- (car pxy-pt) (car enat-pt)))
       (define dy (- (cdr pxy-pt) (cdr enat-pt)))
       (define dist (sqrt (+ (* dx dx) (* dy dy))))
       (if (> dist 9.0) ; physics: >9.0t gap places Bunker 8.0t outside enemy natural toward proxy
           (cons (+ (car enat-pt) (* 8.0 (/ dx dist))) (+ (cdr enat-pt) (* 8.0 (/ dy dist))))
           (cons (* 0.5 (+ (car pxy-pt) (car enat-pt))) (* 0.5 (+ (cdr pxy-pt) (cdr enat-pt)))))]
      [enat-pt enat-pt]
      [(and emain-pt pxy-pt)
       (define dx (- (car pxy-pt) (car emain-pt)))
       (define dy (- (cdr pxy-pt) (cdr emain-pt)))
       (define dist (sqrt (+ (* dx dx) (* dy dy))))
       (if (> dist 20.0) ; physics: W62-P0-1B place Bunker 18.0t outside enemy main toward proxy (enemy natural approach)
           (cons (+ (car emain-pt) (* 18.0 (/ dx dist))) (+ (cdr emain-pt) (* 18.0 (/ dy dist))))
           pxy-pt)]
      [else pxy-pt]))
  (cond
    [(far-from-main? fwd-cand) fwd-cand]
    [(far-from-main? enat-pt) enat-pt]
    [(far-from-main? pxy-pt) pxy-pt]
    [else #f]))

;; Scans `(frame-perception-ally-ths fp)` for active TownHall morph orders that retain their
;; base `unit-type` in live SC2 protobuf until morph completion (`1516 -> orbital-command`,
;; `1450 -> planetary-fortress`, `1216 -> lair`, `1218 -> hive`).
(define (fp-in-progress-th-morph-counts fp)
  (if (not (frame-perception? fp))
      (hasheq)
      (let ([acc (make-hasheq)])
        (for ([th (in-list (frame-perception-ally-ths fp))]
              #:when (hash? th))
          (define raw-ty (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f)))
          (define ords (hash-ref th 'orders #f))
          (define top-ab
            (let ([v (hash-ref th 'order-ability-id 0)])
              (if (real? v) (inexact->exact (truncate v)) 0)))
          (define aids
            (let ([from-ords
                   (if (and (list? ords) (pair? ords))
                       (for/fold ([ids '()]) ([o (in-list ords)])
                         (define aid
                           (cond
                             [(exact-integer? o) o]
                             [(hash? o)
                              (let ([av (hash-ref o 'ability-id (hash-ref o 'ability_id 0))])
                                (if (real? av) (inexact->exact (truncate av)) 0))]
                             [else 0]))
                         (if (> aid 0) (cons aid ids) ids))
                       '())])
              (if (> top-ab 0) (cons top-ab from-ords) from-ords)))
          (define morph-sym
            (cond
              [(and (memv 1516 aids) ; physics: 1516 = UpgradeToOrbital
                    (not (memq raw-ty '(orbital-command orbital-command-flying))))
               'orbital-command]
              [(and (memv 1450 aids) ; physics: 1450 = UpgradeToPlanetaryFortress
                    (not (eq? raw-ty 'planetary-fortress)))
               'planetary-fortress]
              [(and (memv 1216 aids) ; physics: 1216 = MorphToLair
                    (not (memq raw-ty '(lair hive))))
               'lair]
              [(and (memv 1218 aids) ; physics: 1218 = MorphToHive
                    (not (eq? raw-ty 'hive)))
               'hive]
              [else #f]))
          (when morph-sym
            (hash-set! acc morph-sym (add1 (hash-ref acc morph-sym 0)))))
        (for/hasheq ([(k v) (in-hash acc)]) (values k v)))))

;; W60-P0-3A/3C: Deduplicate live-SC2 in-progress TownHall morphs (`orbital-command` /
;; `planetary-fortress` from `command-center`, `lair` from `hatchery`, `hive` from `lair`)
;; so parent + child are never double-counted in `tot` (preventing false `total-bases`
;; spikes during OC or Lair morphs) while preserving callers that already decremented parent.
(define (dedup-in-progress-th-morph-bldgs rdy tot fp [etas #f])
  (define rdy0 (if (hash? rdy) rdy (hasheq)))
  (define tot0
    (cond
      [(not (hash? tot)) (hasheq)]
      [(immutable? tot) tot]
      [else (for/hasheq ([(k v) (in-hash tot)]) (values k v))]))
  (define fp-th-morphs (fp-in-progress-th-morph-counts fp))
  (define (in-prog-child msym)
    (max 0 (- (ht-int tot0 msym 0) (ht-int rdy0 msym 0))))
  (define (already-deducted-parent psym)
    (max 0 (- (ht-int rdy0 psym 0) (ht-int tot0 psym 0))))
  (define (parent-building? psym)
    (and (hash? etas) (hash-has-key? etas psym)))
  (define (pair-adjust psym children)
    (define fp-sum (for/sum ([c (in-list children)]) (ht-int fp-th-morphs c 0)))
    (define tot-ip-sum (for/sum ([c (in-list children)]) (in-prog-child c)))
    (define alr-ded (already-deducted-parent psym))
    (define fp-dup (max 0 (- (min fp-sum tot-ip-sum) alr-ded)))
    (define no-fp-dup
      (if (and (= fp-sum 0)
               (> tot-ip-sum alr-ded)
               (not (parent-building? psym))
               (= (ht-int tot0 psym 0) (ht-int rdy0 psym 0))
               (> (ht-int tot0 psym 0) 0))
          (- tot-ip-sum alr-ded)
          0))
    (define dup-ded (min (ht-int tot0 psym 0) (max fp-dup no-fp-dup)))
    (values dup-ded
            (for/hasheq ([c (in-list children)])
              (values c (max 0 (- (ht-int fp-th-morphs c 0) (in-prog-child c)))))))
  (define-values (dup-cc extra-cc-ht) (pair-adjust 'command-center '(orbital-command planetary-fortress)))
  (define-values (dup-ha extra-ha-ht) (pair-adjust 'hatchery '(lair)))
  (define-values (dup-la extra-la-ht) (pair-adjust 'lair '(hive)))
  (define extra-oc   (hash-ref extra-cc-ht 'orbital-command 0))
  (define extra-pf   (hash-ref extra-cc-ht 'planetary-fortress 0))
  (define extra-lair (hash-ref extra-ha-ht 'lair 0))
  (define extra-hive (hash-ref extra-la-ht 'hive 0))
  (define m1
    (if (> (+ dup-cc extra-oc extra-pf) 0)
        (hash-set (hash-set (hash-set tot0
                                      'orbital-command
                                      (+ (ht-int tot0 'orbital-command 0) extra-oc))
                            'planetary-fortress
                            (+ (ht-int tot0 'planetary-fortress 0) extra-pf))
                  'command-center
                  (max 0 (- (ht-int tot0 'command-center 0) dup-cc extra-oc extra-pf)))
        tot0))
  (define m2
    (if (> (+ dup-ha extra-lair) 0)
        (hash-set (hash-set m1 'lair (+ (ht-int m1 'lair 0) extra-lair))
                  'hatchery
                  (max 0 (- (ht-int m1 'hatchery 0) dup-ha extra-lair)))
        m1))
  (if (> (+ dup-la extra-hive) 0)
      (hash-set (hash-set m2 'hive (+ (ht-int m2 'hive 0) extra-hive))
                'lair
                (max 0 (- (ht-int m2 'lair 0) dup-la extra-hive)))
      m2))

(define (known-proxy-building? owm)
  (and (opponent-world-model? owm)
       (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
         (and (tracked-enemy-bldg-is-proxy? rec)
              (not (memq (tracked-enemy-bldg-canon-type rec) '(pylon engineering-bay)))))))

;; A scouted empty main is indirect evidence. A proxy seen earlier remains
;; direct evidence even after the scout leaves vision.
(define (verified-proxy-or-missing-prod? owm fp enemy-race frame)
  (define sum (resolve-owm-summary owm))
  (define sig (owm-build-control-signals owm))
  (define ts (and (frame-perception? fp) (frame-perception-threat-summary fp)))
  (define conf-enemy-bases
    (max 1
         (owm-control-signals-confirmed-bases sig)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)))
  (define protoss-nat-wall-fe-window?
    (and (eq? enemy-race 'Protoss)
         (< frame 2060) ; pro-data: < 92.0s (2060f) standard Protoss natural-wall 1-Gate FE window
         (opponent-world-model? owm)
         (let* ([nat-pd (findf (lambda (p) (eq? (pad-belief-entry-label p) 'enemy-natural))
                               (opponent-world-model-pads owm))]
                [nat-unscouted? (or (not nat-pd) (eq? (pad-belief-entry-state nat-pd) 'unscouted))]
                [ep (findf (lambda (p) (eq? (pad-belief-entry-label p) 'enemy-main))
                           (opponent-world-model-pads owm))]
                [emx (if ep (pad-belief-entry-x ep) SC2-DEFAULT-ENEMY-BASE-X)]
                [emy (if ep (pad-belief-entry-y ep) SC2-DEFAULT-ENEMY-BASE-Y)]
                [main-pylons
                 (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                   (if (and (eq? (tracked-enemy-bldg-canon-type rec) 'pylon)
                            (<= (+ (sqr (- (tracked-enemy-bldg-x rec) emx))
                                   (sqr (- (tracked-enemy-bldg-y rec) emy)))
                                196.0)) ; physics: <= 14.0t^2 Pylon placed inside enemy main
                       1 0))]
                [conf-geysers (if sum (opponent-world-summary-confirmed-geysers sum) 0)])
           (and nat-unscouted?
                (or (= main-pylons 0) ; pro-data: 0 main Pylons = Pylon #1 + Gate #1 built at natural wall
                    (= conf-geysers 1)))))) ; pro-data: 1 main Assimilator = standard 16-Gate 17-Gas 20-Nexus FE
  (and (<= conf-enemy-bases 1)
       (not (not (or (and ts (threat-summary-proxy? ts))
                     (known-proxy-building? owm)
                     (and (not (eq? enemy-race 'Zerg)) ; physics: Zerg trains from Hatcheries, so 0 Rax/Gate in main is normal
                          (owm-scouted-enemy-main? owm)
                          (= (owm-home-prod-count owm) 0)
                          (not protoss-nat-wall-fe-window?)
                          (>= frame 1747))))))) ; pro-data: >= 78.0s (1747f) scouted empty P/T main = proxy

(define BO-ENEMY-TH-SYMS
  '(command-center orbital-command planetary-fortress
    command-center-flying orbital-command-flying
    nexus hatchery lair hive))

(define (known-enemy-townhall-count owm sum fp)
  (define owm-th-cnt
    (if (opponent-world-model? owm)
        (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
          (if (memq (tracked-enemy-bldg-canon-type rec) BO-ENEMY-TH-SYMS) 1 0))
        0))
  (define sum-th-cnt
    (if sum
        (let ([kb (opponent-world-summary-known-bldg-counts sum)])
          (for/sum ([s (in-list BO-ENEMY-TH-SYMS)]) (ht-int kb s 0)))
        0))
  (max owm-th-cnt
       sum-th-cnt
       (if sum (opponent-world-summary-confirmed-bases sum) 0)
       (if (frame-perception? fp) (length (frame-perception-enemy-ths fp)) 0)))

(define (ally-and-enemy-main-anchors owm fp)
  (define th-pts
    (if (frame-perception? fp)
        (filter-map
         (lambda (th)
           (and (hash? th)
                (real? (hash-ref th 'x #f))
                (real? (hash-ref th 'y #f))
                (cons (exact->inexact (hash-ref th 'x))
                      (exact->inexact (hash-ref th 'y)))))
         (frame-perception-ally-ths fp))
        '()))
  (define our-main-pt (and (pair? th-pts) (car th-pts)))
  (define enemy-main-pt
    (or (and (opponent-world-model? owm)
             (let ([mp (findf (lambda (p) (eq? (pad-belief-entry-label p) 'enemy-main))
                              (opponent-world-model-pads owm))])
               (and mp (cons (exact->inexact (pad-belief-entry-x mp))
                             (exact->inexact (pad-belief-entry-y mp))))))
        (let ([ebpts (owm-confirmed-enemy-base-pts owm)])
          (and (pair? ebpts) (pair? (car ebpts))
               (real? (caar ebpts)) (real? (cdar ebpts))
               (cons (exact->inexact (caar ebpts)) (exact->inexact (cdar ebpts)))))
        (cons (exact->inexact SC2-DEFAULT-ENEMY-BASE-X)
              (exact->inexact SC2-DEFAULT-ENEMY-BASE-Y))))
  (values th-pts our-main-pt enemy-main-pt))

(define (enemy-pt-on-our-half? th-pts our-main-pt enemy-main-pt ex ey)
  (if (pair? th-pts)
      (or (for/or ([pt (in-list th-pts)])
            (<= (+ (sqr (- ex (car pt))) (sqr (- ey (cdr pt))))
                BO-CROSS-MAP-TH-RADIUS-SQ))
          (and our-main-pt
               enemy-main-pt
               (> (+ (sqr (- (car our-main-pt) (car enemy-main-pt)))
                     (sqr (- (cdr our-main-pt) (cdr enemy-main-pt))))
                  400.0) ; physics: 20.0t^2 distinct main-to-main separation sanity floor
               (< (+ (sqr (- ex (car our-main-pt))) (sqr (- ey (cdr our-main-pt))))
                  (+ (sqr (- ex (car enemy-main-pt))) (sqr (- ey (cdr enemy-main-pt)))))))
      (and enemy-main-pt
           (> (+ (sqr (- ex (car enemy-main-pt))) (sqr (- ey (cdr enemy-main-pt))))
              BO-CROSS-MAP-TH-RADIUS-SQ))))

(define (fp-crossed-enemy-combat-val owm fp)
  (if (not (frame-perception? fp))
      0.0
      (let-values ([(th-pts our-main-pt enemy-main-pt) (ally-and-enemy-main-anchors owm fp)])
        (define grid (frame-perception-enemy-all-grid fp))
        (define entries (spatial-grid-entries grid))
        (for/fold ([tot 0.0]) ([i (in-range (spatial-grid-count grid))])
          (define e (vector-ref entries i))
          (if (and (fp-entry-combat? e)
                   (enemy-pt-on-our-half? th-pts our-main-pt enemy-main-pt
                                          (fp-entry-x e) (fp-entry-y e)))
              (+ tot (fp-entry-val e))
              tot)))))

(define (crossed-enemy-unit-count owm fp sym)
  (define-values (th-pts our-main-pt enemy-main-pt) (ally-and-enemy-main-anchors owm fp))
  (define fp-cnt
    (if (frame-perception? fp)
        (let* ([grid (frame-perception-enemy-all-grid fp)]
               [entries (spatial-grid-entries grid)])
          (for/sum ([i (in-range (spatial-grid-count grid))])
            (define e (vector-ref entries i))
            (if (and (eq? (fp-entry-sym e) sym)
                     (enemy-pt-on-our-half? th-pts our-main-pt enemy-main-pt
                                            (fp-entry-x e) (fp-entry-y e)))
                1
                0)))
        0))
  (define owm-cnt
    (if (opponent-world-model? owm)
        (for/sum ([u (in-hash-values (opponent-world-model-known-units owm))])
          (if (and (eq? (tracked-enemy-unit-type u) sym)
                   (enemy-pt-on-our-half? th-pts our-main-pt enemy-main-pt
                                          (exact->inexact (tracked-enemy-unit-x u))
                                          (exact->inexact (tracked-enemy-unit-y u))))
              1
              0))
        0))
  (max fp-cnt owm-cnt))

(define (early-rush-unit-signature? owm fp frame)
  (and (<= frame BO-EARLY-RUSH-UNIT-MAX-FR)
       (let* ([sum (resolve-owm-summary owm)]
              [ku (if sum (opponent-world-summary-known-unit-counts sum) (hasheq))]
              [has-spatial? (or (frame-perception? fp) (opponent-world-model? owm))]
              [ecnt (lambda (sym)
                      (max (if (frame-perception? fp) (fp-enemy-count fp sym) 0)
                           (ht-int ku sym 0)))])
         (or (if has-spatial?
                 (>= (crossed-enemy-unit-count owm fp 'marauder) 1) ; pro-data: >= 1 Marauder across map signals proxy rush
                 (>= (ht-int ku 'marauder 0) 2)) ; pro-data: >= 2 Marauders fallback when spatial coords omitted
             (if has-spatial?
                 (or (>= (crossed-enemy-unit-count owm fp 'zealot) 2) ; pro-data: >= 2 Zealots across map signals 2-Gate/proxy rush
                     (>= (ecnt 'zealot) 3)) ; pro-data: >= 3 1-base Zealots before 3:45 signals multi-Gate Zealot rush
                 (>= (ht-int ku 'zealot 0) 3)) ; pro-data: >= 3 1-base Zealots fallback when spatial coords omitted
             (>= (ecnt 'ravager) 1) ; pro-data: >= 1 1-base Ravager before 3:45 signals 1-base Ravager rush
             (>= (ecnt 'roach) 4) ; pro-data: >= 4 1-base Roaches before 3:45 signals 1-base Roach rush
             (>= (ecnt 'siege-tank) 1) ; pro-data: >= 1 Siege Tank before 3:45 signals 1-base push
             (>= (ecnt 'siege-tank-sieged) 1)
             (>= (ecnt 'cyclone) 1) ; pro-data: >= 1 Cyclone before 3:45 signals early Factory pressure
             (>= (ecnt 'reaper) 2))))) ; pro-data: >= 2 Reapers before 3:45 signals multi-Reaper rush

;; True ONLY when verified scouting / combat evidence confirms the opponent skipped expanding:
;;   1. Overdue expansion pad was actually inspected after `nat-pro-frame` / `third-pro-frame`
;;      and confirmed empty within the last 75s, OR
;;   2. >= 3 enemy production structures or an offensive proxy structure observed on 1 base, OR
;;   3. Real multi-unit enemy attack (`visible-army-val >= 200.0`) arrived before 4:00.
(define (verified-enemy-stopped-expanding? owm fp our-race enemy-race frame)
  (define sum (resolve-owm-summary owm))
  (define conf-b
    (max 1 (if sum (opponent-world-summary-confirmed-bases sum) 1)))
  (define est-g
    (max (owm-estimated-enemy-gases owm)
         (if sum (opponent-world-summary-confirmed-geysers sum) 0)))
  (void est-g)
  (define nat-pro-fr (pro-natural-frame enemy-race our-race))
  (define third-pro-fr (pro-third-frame enemy-race our-race))

  (define enemy-th-cnt (known-enemy-townhall-count owm sum fp))
  (define pt-1base-pad-gate-ok?
    (or (> conf-b 1)
        (not (memq enemy-race '(Terran Protoss)))
        (and (>= frame BO-PT-1BASE-PAD-CONFIRM-FR)
             (owm-scouted-enemy-main? owm)
             (<= enemy-th-cnt 1)))) ; physics: <= 1 TownHall across main+nat rules out high-ground 2nd CC

  (define pad-inspected-empty?
    (and pt-1base-pad-gate-ok?
         (cond
           [(opponent-world-model? owm)
            (define pads (opponent-world-model-pads owm))
            (define target-label (if (<= conf-b 1) 'enemy-natural 'enemy-third))
            (define min-clear-fr (if (<= conf-b 1) nat-pro-fr third-pro-fr))
            (define pad
              (or (findf (lambda (p) (eq? (pad-belief-entry-label p) target-label)) pads)
                  (and (<= conf-b 1) (>= (length pads) 2) (second pads))))
            (and pad
                 (eq? (pad-belief-entry-state pad) 'confirmed-empty)
                 (>= (pad-belief-entry-last-cleared-frame pad) min-clear-fr)
                 (<= (- frame (pad-belief-entry-last-cleared-frame pad)) BO-PAD-CLEAR-FRESH-FRAMES))]
           [(opponent-world-summary? owm)
            (and (opponent-world-summary-stopped-expanding? owm)
                 (not (opponent-world-summary-unscouted-expansion-ambiguity? owm)))]
           [else #f])))

  (define obs-prod-cnt
    (cond
      [(opponent-world-model? owm)
       (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
         (if (hash-ref BO-OBS-PROD-SYMS (tracked-enemy-bldg-canon-type rec) #f) 1 0))]
      [sum (opponent-world-summary-production-facility-count sum)]
      [else 0]))

  (define proxy-bldg-1b?
    (verified-proxy-or-missing-prod? owm fp enemy-race frame))

  (define early-multi-unit-attack?
    (or (early-rush-unit-signature? owm fp frame)
        (and (<= frame BO-EARLY-ATTACK-MAX-FRAME) ; pro-data: <= 4:00 early multi-unit pressure arrival
             (frame-perception? fp)
             (>= (fp-crossed-enemy-combat-val owm fp) BO-EARLY-ATTACK-MIN-VAL))))

  (not (not (or pad-inspected-empty?
                (and (<= conf-b 1) (or (>= obs-prod-cnt 3) proxy-bldg-1b?)) ; pro-data: >= 3 1-base prod = all-in
                early-multi-unit-attack?))))

(define (zerg-roach-ling-flood-detected? st owm sum sig fp enemy-race frame #:anchors [anchors #f])
  (define prev-f0 (hash-ref BO-ST-FIRST-STEP-FR-HT st #f))
  (when (or (not prev-f0) (< frame prev-f0))
    (hash-set! BO-ST-FIRST-STEP-FR-HT st frame)
    (hash-remove! BO-ST-ZERG-EARLY-RW-HT st))
  (define first-f0 (hash-ref BO-ST-FIRST-STEP-FR-HT st frame))
  (and (eq? enemy-race 'Zerg)
       (let* ([kb (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))]
              [ku (if sum (opponent-world-summary-known-unit-counts sum) (hasheq))]
              [cu (owm-calibrated-unit-counts owm)]
              [seen (lambda (sym)
                      (max (if (frame-perception? fp) (fp-enemy-count fp sym) 0)
                           (ht-int ku sym 0)))]
              [observed-roaches? (positive? (+ (seen 'roach) (seen 'ravager)))]
              [rw-now? (> (max (if (frame-perception? fp) (fp-enemy-count fp 'roach-warren) 0)
                               (ht-int kb 'roach-warren 0))
                          0)]
              [owm-early-rw?
               (and (opponent-world-model? owm)
                    (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                      (and (eq? (tracked-enemy-bldg-canon-type rec) 'roach-warren)
                           (<= (tracked-enemy-bldg-start-frame rec) BO-ZERG-EARLY-RW-MAX-FRAME))))]
              [unit-inferred-early-rw?
               (and (<= frame BO-ZERG-EARLY-ROACH-MAX-FR)
                    observed-roaches?)])
         (when (and (or (and (<= frame BO-ZERG-EARLY-RW-MAX-FRAME) rw-now?)
                        owm-early-rw?
                        unit-inferred-early-rw?)
                    (not (hash-ref BO-ST-ZERG-EARLY-RW-HT st #f)))
           (hash-set! BO-ST-ZERG-EARLY-RW-HT st #t))
         (define early-rw?
           (or (hash-ref BO-ST-ZERG-EARLY-RW-HT st #f)
               owm-early-rw?
               unit-inferred-early-rw?
               (and (not (opponent-world-model? owm))
                    rw-now?
                    (> first-f0 BO-ZERG-EARLY-RW-MAX-FRAME))))
         (define bel-drones
           (max (owm-control-signals-estimated-workers sig)
                (if sum (opponent-world-summary-estimated-workers sum) 0)))
         (define bel-army-val
           (max (if (frame-perception? fp) (exact->inexact (fp-enemy-visible-army-val fp)) 0.0)
                (exact->inexact (owm-control-signals-believed-army-value sig))
                (exact->inexact (if sum (opponent-world-summary-believed-total-army-value sum) 0))))
         (define enemy-upgs
           (append (let ([u0 (owm-calibrated-upgrades owm)]) (if (list? u0) u0 '()))
                   (let ([u1 (if sum (owm-calibrated-upgrades sum) '())]) (if (list? u1) u1 '()))
                   (if (and (hash? anchors) (list? (hash-ref anchors 'enemy-upgrades #f)))
                       (hash-ref anchors 'enemy-upgrades)
                       '())))
         (define has-metabolic-boost?
           (not (not (for/or ([u (in-list enemy-upgs)])
                       (or (memq u '(metabolic-boost zergling-movementspeed zergling-speed))
                           (eqv? u 66)))))) ; sc2-constant: 66 MetabolicBoost upgrade ID
         (define speedling-flood?
           (and has-metabolic-boost?
                (>= (max (seen 'zergling) (ht-int cu 'zergling 0)) 12) ; pro-data: >= 12 Speedlings <= 330s with cut Drones or >= 700 army val
                (or (and (> bel-drones 0) (< bel-drones BO-ZERG-FLOOD-MAX-DRONES))
                    (>= bel-army-val BO-ZERG-FLOOD-ARMY-VAL))))
         (and (>= frame BO-ALLIN-DETECT-MIN-FRAME)
              (<= frame BO-ZERG-FLOOD-MAX-FRAME)
              (or (and early-rw?
                       (or (and (>= frame BO-ZERG-FLOOD-MIN-FRAME)
                                (> bel-drones 0)
                                (< bel-drones BO-ZERG-FLOOD-MAX-DRONES)
                                ;; A third base can briefly depress the Drone
                                ;; estimate. Require pressure before treating
                                ;; its Roach defenders as an incoming flood.
                                (or (< (owm-control-signals-confirmed-bases sig) 3) ; pro-data: third Hatchery
                                    (and (frame-perception? fp)
                                         (or (fp-enemy-near-th-38? fp)
                                             (>= (fp-crossed-enemy-combat-val owm fp) BO-EARLY-ATTACK-MIN-VAL)))))
                           ;; A second Hatchery can fund a large forecast while
                           ;; producing only Queens and Drones. Require evidence
                           ;; of the wave before abandoning our expansion.
                           (and (>= bel-army-val BO-ZERG-FLOOD-ARMY-VAL)
                                (or (< (owm-control-signals-confirmed-bases sig) 2)
                                    observed-roaches?
                                    (and (frame-perception? fp)
                                         (>= (fp-crossed-enemy-combat-val owm fp)
                                             BO-EARLY-ATTACK-MIN-VAL))))))
                  speedling-flood?)))))

(define (collect-enemy-air-or-cloak-tech? owm sum fp anchors)
  (define kb0 (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define ku0 (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define owm-stl
    (if (opponent-world-model? owm)
        (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
          (if (eq? (tracked-enemy-bldg-canon-type rec) 'starport-techlab) 1 0))
        0))
  (define kb-m
    (for/fold ([h (hash-set kb0 'starport-techlab (max owm-stl (ht-int kb0 'starport-techlab 0)))])
              ([bs (in-list '(starport-techlab fusion-core spire greater-spire dark-shrine stargate fleet-beacon))])
      (hash-set h bs (max (ht-int h bs 0) (if (frame-perception? fp) (fp-enemy-count fp bs) 0)))))
  (define ku-m
    (for/fold ([h ku0])
              ([us (in-list '(banshee battlecruiser mutalisk brood-lord dark-templar oracle void-ray carrier tempest))])
      (hash-set h us (max (ht-int h us 0) (if (frame-perception? fp) (fp-enemy-count fp us) 0)))))
  (define upgs
    (append (let ([cu (owm-calibrated-upgrades owm)]) (if (list? cu) cu '()))
            (if (and (hash? anchors) (list? (hash-ref anchors 'enemy-upgrades #f)))
                (hash-ref anchors 'enemy-upgrades)
                '())))
  (enemy-air-or-cloak-tech-confirmed? #:known-buildings kb-m #:known-units ku-m #:known-upgrades upgs))

(define (build-bo-eval-world-and-scouts st input)
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  ;; The default picked before scouting can belong to a different matchup.
  ;; Resolve it before the supply and expansion checks read the active book.
  ;; Preserve completed steps, explicit plans and defensive transitions.
  (define active (macro-engine-state-active-playbook st))
  (when (and active (memq enemy-race '(Terran Protoss Zerg))
             (not (macro-step-input-override-playbook input))
             (not (macro-engine-state-bo-branched-reason st))
             (not (macro-engine-state-bo-handoff-active? st))
             (or (eq? active (lookup-default-playbook race 'Random))
                 (eq? active (lookup-default-playbook race 'Unknown))))
    (define resolved (lookup-default-playbook race enemy-race))
    (unless (eq? active resolved)
      (set-macro-engine-state-active-playbook! st resolved)))
  (define frame (macro-step-input-frame input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define prod-snap (update-monotonic-produced-units! st input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (owm-build-control-signals owm))
  (define ts (and (frame-perception? fp) (frame-perception-threat-summary fp)))

  ;; Account for live TownHall morph orders. Keep Gateway and Warp Gate
  ;; counts separate. Both the step evaluator and ledger sum those types.
  (define dedup-tot
    (dedup-in-progress-th-morph-bldgs rdy tot fp (macro-step-input-in-progress-etas-sec input)))
  (define r-bases
    (case race
      [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
      [(Protoss) (count-equivalent-structures rdy 'nexus)]
      [else      (count-equivalent-structures rdy 'command-center)]))
  (define t-bases
    (case race
      [(Zerg)    (count-equivalent-structures dedup-tot 'hatchery)]
      [(Protoss) (count-equivalent-structures dedup-tot 'nexus)]
      [else      (count-equivalent-structures dedup-tot 'command-center)]))

  (define rdy-aug
    (let* ([h0 (if (hash? rdy) rdy (hasheq))]
           [h1 (hash-set h0 'hatchery (count-equivalent-structures h0 'hatchery))]
           [h2 (hash-set h1 'lair (count-equivalent-structures h1 'lair))]
           [h3 (hash-set h2 'spire (count-equivalent-structures h2 'spire))]
           [h4 (hash-set h3 'command-center (count-equivalent-structures h3 'command-center))])
      h4))
  (define tot-aug
    (let* ([h1 (hash-set dedup-tot 'hatchery (count-equivalent-structures dedup-tot 'hatchery))]
           [h2 (hash-set h1 'lair (count-equivalent-structures h1 'lair))]
           [h3 (hash-set h2 'spire (count-equivalent-structures h2 'spire))]
           [h4 (hash-set h3 'command-center (count-equivalent-structures h3 'command-center))])
      h4))

  (define near-home-26?
    (and (frame-perception? fp) (fp-enemy-near-th-26? fp)))
  (define near-home-38?
    (and (frame-perception? fp) (fp-enemy-near-th-38? fp)))
  (define anchors (macro-step-input-anchors-xy input))
  (define-values (home-val-34 _home-val-18 _home-sup-34 real-home-threat?)
    (fp-inner-home-threat-values fp anchors))
  (define home-breach-threat?
    (and near-home-26? real-home-threat? (>= home-val-34 BO-HOME-THREAT-VAL-34)))
  (define nat-xy (and (hash? anchors) (hash-ref anchors 'natural #f)))
  (define nat-blocked?
    (and (not home-breach-threat?)
         (cond
           [(and (frame-perception? fp) (pair? nat-xy)
                 (real? (car nat-xy)) (real? (cdr nat-xy)))
            (fp-pad-contested? fp (exact->inexact (car nat-xy)) (exact->inexact (cdr nat-xy)))]
           [(refusal-active? (macro-step-input-physical-refusals input)
                             (race-expand-sym race)
                             frame)
            #t]
           [else #f])))
  (define nat-safe?
    (and (not nat-blocked?)
         (not home-breach-threat?)))

  (define workers
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))

  (define world
    (bo-eval-world
     race
     enemy-race
     frame
     (macro-step-input-minerals input)
     (macro-step-input-gas input)
     (macro-step-input-supply-used input)
     (macro-step-input-supply-cap input)
     workers
     r-bases
     t-bases
     rdy-aug
     tot-aug
     (if (hash? units) units (hasheq))
     prod-snap
     (macro-step-input-researched-upgrades input)
     (macro-step-input-pending-upgrades input)
     nat-safe?))

  (define worker-rush?
    (and (bo-early-worker-rush-gate-ok? frame fp sum sig anchors)
         (or (and ts (threat-summary-worker-rush? ts))
             (and sum (opponent-world-summary-early-worker-rush-active? sum))
             (and (hash? anchors) (eq? (hash-ref anchors 'worker-rush-latched? #f) #t)))))
  (define conf-enemy-bases
    (max 1
         (owm-control-signals-confirmed-bases sig)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)
         (if (frame-perception? fp) (length (frame-perception-enemy-ths fp)) 0)))
  (define obs-zergling-cnt
    (max (if (frame-perception? fp) (fp-enemy-count fp 'zergling) 0)
         (if sum (ht-int (opponent-world-summary-known-unit-counts sum) 'zergling) 0)))
  (define early-pool?
    (or (owm-early-pool-latched? owm)
        (owm-control-signals-early-pool-latched? sig)
        (and (<= frame BO-EARLY-POOL-MAX-FRAME) ; pro-data: <= 2:50 early pool window
             (> obs-zergling-cnt 0)
             (or (< conf-enemy-bases 2) ; physics: 1-base Zerglings <= 2:50 confirm early pool
                 (and (<= frame BO-EARLY-POOL-2BASE-MAX-FR)
                      (>= obs-zergling-cnt 4)) ; pro-data: >= 4 Lings <= 2:05 on 2 bases precedes standard 17-Pool
                 (>= obs-zergling-cnt BO-EARLY-POOL-2BASE-FLOOD) ; pro-data: >= 10 Lings <= 2:50 on 2 bases = Speedling flood
                 real-home-threat?))))
  (define est-enemy-bases
    (max conf-enemy-bases
         (owm-estimated-enemy-bases owm)))
  (define believed-enemy-prod
    (max (owm-control-signals-production-facility-count sig)
         (if sum (opponent-world-summary-production-facility-count sum) 0)
         (if (opponent-world-model? owm)
             (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
               (if (hash-ref BO-OBS-PROD-SYMS (tracked-enemy-bldg-canon-type rec) #f) 1 0))
             0)))
  (define zerg-rl-flood?
    (zerg-roach-ling-flood-detected? st owm sum sig fp enemy-race frame #:anchors anchors))
  (define multi-fac-rush-flood?
    (or (and (>= frame 2240) ; pro-data: >= 1:40 (2240f) after opening Rax/Gate+Gas, before 1:44 Natural CC
             (<= conf-enemy-bases 1)
             (<= est-enemy-bases 1)
             (>= believed-enemy-prod 3)) ; pro-data: >= 3 confirmed 1-base production facilities (e.g., 3-Rax Reaper / 3-Gate) = immediate all-in
        (and (>= frame BO-ALLIN-DETECT-MIN-FRAME)
             (or zerg-rl-flood?
                 (and (= est-enemy-bases 2)
                      (or (and (<= frame 3920) (>= believed-enemy-prod 3)) ; pro-data: <= 2:55 2-base 3+ Rax/Gate rush
                          (and (<= frame 5152) (>= believed-enemy-prod 4)) ; pro-data: <= 3:50 2-base 4+ Rax/Gate flood
                          (and (>= believed-enemy-prod 4)
                               (owm-control-signals-stopped-expanding? sig))))))))
  (define verified-1base-ev?
    (and (<= conf-enemy-bases 1)
         (verified-enemy-stopped-expanding? owm fp race enemy-race frame)))
  ;; Gate `proxy-or-missing-prod?` strictly on `<= 1` confirmed enemy base AND verified
  ;; physical proxy or scouted empty P/T main (never firing on unverified `inferred-proxy-rush-floor`
  ;; when enemy main is unscouted or when `conf-enemy-bases >= 2`).
  (define proxy-or-missing-prod?
    (verified-proxy-or-missing-prod? owm fp enemy-race frame))
  ;; Spatial cannon/bunker/proxy-pylon rush check: require the offensive enemy building ITSELF
  ;; (`photon-cannon`, `bunker`, `spine-crawler`, or Protoss `pylon`/`forge`) to lie within 38.0t
  ;; of an allied TownHall so an enemy scout + an enemy-main Pylon never false-fires (#5172480 fix).
  (define spatial-rush-bldg-near-th?
    (and (frame-perception? fp)
         (let ([grid (frame-perception-enemy-all-grid fp)]
               [ths (frame-perception-ally-ths fp)])
           (cond
             [(pair? ths)
              (for/or ([th (in-list ths)] #:when (hash? th))
                (define tx (hash-ref th 'x #f))
                (define ty (hash-ref th 'y #f))
                (and (real? tx) (real? ty)
                     (fp-grid-ormap-within
                      grid (exact->inexact tx) (exact->inexact ty) 38.0 ; physics: 38.0t own-base perimeter radius
                      (lambda (e _d2)
                        (and (fp-entry-bldg? e)
                             (let ([esym (fp-entry-sym e)])
                               (or (memq esym '(photon-cannon bunker spine-crawler))
                                   (and (eq? enemy-race 'Protoss)
                                        (memq esym '(pylon forge)))))))
                      #:include-bldgs? #t)))]
             [else
              (and near-home-38?
                   (or (> (fp-enemy-count fp 'photon-cannon) 0)
                       (> (fp-enemy-count fp 'bunker) 0)))]))))
  (define cannon-rush?
    (and (<= frame BO-CANNON-RUSH-MAX-FRAME) ; pro-data: <= 3:20 cannon/bunker rush window
         (or spatial-rush-bldg-near-th?
             (and near-home-38?
                  (not (and (frame-perception? fp) (pair? (frame-perception-ally-ths fp))))
                  sum
                  (or (> (ht-int (opponent-world-summary-known-bldg-counts sum) 'photon-cannon) 0)
                      (> (ht-int (opponent-world-summary-known-bldg-counts sum) 'bunker) 0))))))
  ;; In 21 pro TvT openings from 2024 with this production by 1:40,
  ;; all made at least three Reapers by 3:30. Use observed buildings
  ;; before reserving the natural. Do not count predicted production.
  ;; In PvT the same scout preceded repeated Reaper waves. Switch to
  ;; the defensive opening so the Core can start before the Nexus.
  ;; Buildings alone do not trigger the emergency battery or unit counts.
  (define early-double-rax-gas?
    (and (memq race '(Terran Protoss)) (eq? enemy-race 'Terran)
         (<= frame (SC2-SECONDS->FRAMES 100.0)) ; pro-data: before the usual natural
         (= t-bases 1)
         (<= conf-enemy-bases 1)
         (let ([known (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))])
           (define (seen sym)
             (max (ht-int known sym 0)
                  (if (frame-perception? fp) (fp-enemy-count fp sym) 0)))
           (and (>= (seen 'barracks) 2)
                (>= (+ (seen 'refinery) (seen 'refinery-rich)) 2)
                (zero? (+ (seen 'barracks-techlab) (seen 'barracks-reactor)
                          (seen 'factory) (seen 'starport)))
                (<= (known-enemy-townhall-count owm sum fp) 1)))))
  (define one-base-allin?
    (or multi-fac-rush-flood?
        early-double-rax-gas?
        (and (<= conf-enemy-bases 1)
             (early-rush-unit-signature? owm fp frame))
        (and verified-1base-ev?
             (or (>= frame BO-ALLIN-DETECT-MIN-FRAME) ; pro-data: >= 115s verified 1-base non-expanding all-in
                 (eq? (owm-scenario-anomaly owm race) 'allin-base-deficit)
                 (and (frame-perception? fp)
                      (>= (fp-crossed-enemy-combat-val owm fp) BO-EARLY-ATTACK-MIN-VAL))))))
  (define enemy-1b-2gas-tech-fac?
    (and (<= conf-enemy-bases 1)
         (<= (known-enemy-townhall-count owm sum fp) 1) ; physics: <= 1 enemy TownHall rules out high-ground 2nd CC
         (owm-scouted-enemy-main? owm)
         (let ([kb (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))])
           (> (+ (ht-int kb 'factory 0)
                 (ht-int kb 'starport 0)
                 (ht-int kb 'starport-techlab 0)
                 (ht-int kb 'fusion-core 0)
                 (ht-int kb 'robotics-facility 0)
                 (ht-int kb 'stargate 0)
                 (ht-int kb 'twilight-council 0)
                 (ht-int kb 'dark-shrine 0)
                 (ht-int kb 'lair 0)
                 (ht-int kb 'spire 0)
                 (ht-int kb 'greater-spire 0)
                 (ht-int kb 'nydus-network 0))
              0))))
  (define one-base-2gas?
    (and (<= conf-enemy-bases 1)
         (or (owm-enemy-1base-double-gas? owm)
             (owm-control-signals-enemy-1base-double-gas? sig))
         (or proxy-or-missing-prod?
             verified-1base-ev?
             enemy-1b-2gas-tech-fac?)))

  (define scouts
    (register-bo-scout-air-or-cloak-tech!
     (bo-scout-signals
      worker-rush?
      early-pool?
      proxy-or-missing-prod?
      cannon-rush?
      one-base-allin?
      one-base-2gas?
      nat-blocked?)
     (collect-enemy-air-or-cloak-tech? owm sum fp anchors)))

  (values world scouts))

;; True when the active playbook is still pre-handoff and contains an unsatisfied pre-16 step
;; (so `supply-governor` yields exact 14-Depot / 14-Pylon / 14-Overlord timings to `bo-executor`).
(define (playbook-owns-pre16-supply? pb world handoff-active?)
  (and (bo-playbook? pb)
       (not handoff-active?)
       (pair? (bo-playbook-steps pb))
       (for/or ([s (in-list (bo-playbook-steps pb))])
         (and (not (bo-step-satisfied? s world))
              (eq? (bo-trigger-kind (bo-step-trigger s)) 'supply)
              (<= (bo-trigger-threshold (bo-step-trigger s)) 15))))) ; pro-data: <= 15 supply opening trigger

(define (ready-building? e)
  (define u (fp-entry-unit e))
  (>= (hash-ref u 'build-progress (hash-ref u 'build_progress 1.0))
      SC2-BUILD-COMPLETE-PROGRESS))

(define (main-without-natural? fp anchors main-types natural-types #:ready? [ready? #f])
  ;; Check each side of the wall separately. A forward Pylon cannot
  ;; support the first Gateway or keep the home defense powered.
  (define (near? key radius types)
    (define pt (hash-ref anchors key))
    (fp-grid-ormap-within
     (frame-perception-ally-all-grid fp) (car pt) (cdr pt) radius
     (lambda (entry _d2)
       (and (fp-entry-bldg? entry) (memq (fp-entry-sym entry) types)
            (or (not ready?) (ready-building? entry))))))
  (and (frame-perception? fp) (hash? anchors)
       (pair? (hash-ref anchors 'main #f)) (pair? (hash-ref anchors 'natural #f))
       (near? 'main 18.0 main-types) ; physics: main placement radius
       (not (near? 'natural 14.0 natural-types)))) ; pro-data: PvZ opening wall zone

(define (opening-directives race enemy-race pb step)
  ;; The two-base timing is shared with PvT. Resolve the same wall for
  ;; both the builder's walk and the funded order, before a Pool is seen.
  (define dirs (bo-step-directives step))
  (if (and (eq? race 'Protoss) (eq? enemy-race 'Zerg)
           (eq? (bo-playbook-archetype pb) 'two-base-timing)
           (eq? (bo-step-directives-placement dirs) 'auto)
           (memq (bo-step-target-sym step) '(pylon gateway cybernetics-core))
           (= (bo-step-target-count step) 1))
      (struct-copy bo-directives dirs [placement 'natural-wall])
      dirs))

(define (opening-pylon-reservation output)
  (define rs (macro-step-output-reservations output))
  (and (pair? rs)
       (not (eq? (macro-step-output-posture output) 'defend-worker-rush))
       (eq? (ledger-request-id (ledger-reservation-req (car rs))) 'pylon)
       (car rs)))

;; The Gateway target is a waiting point beside the Pylon. The natural
;; expansion target is the center of the pad itself. A Drone still
;; gathering nearby needs its move even inside the Hatchery footprint.
(define (opening-builder-needs-move? structure worker x y moving-near?)
  (define radius
    (case structure
      [(gateway) 1.5] ; physics: half a Gateway footprint
      [(hatchery) 2.5])) ; physics: half a Hatchery footprint
  (and (not (moving-near? worker x y radius))
       (or (eq? structure 'hatchery)
           (> (+ (sqr (- (hash-ref worker 'x) x)) (sqr (- (hash-ref worker 'y) y)))
              (sqr radius)))))

;; A Probe at the mineral line can spend the last part of the first
;; Pylon warp-in walking. The Gateway still needs a funded build order.
(define (opening-gateway-walk-target input output)
  (define fp (macro-step-input-perception input))
  (define totals (macro-step-input-total-bldg-counts input))
  (define front (macro-step-output-bo-front output))
  (define miners (macro-step-input-mineral-harvesters input))
  (define anchors (macro-step-input-anchors-xy input))
  (and (eq? (macro-step-input-race input) 'Protoss)
       (= (hash-ref totals 'pylon 0) 1)
       ;; Power can arrive before the minerals. Keep the Probe assigned
       ;; while the Gateway is first in line for funding.
       (or (zero? (hash-ref (macro-step-input-ready-bldg-counts input) 'pylon 0))
           (let ([rs (macro-step-output-reservations output)])
             (and (pair? rs)
                  (eq? (ledger-request-id (ledger-reservation-req (car rs))) 'gateway))))
       (zero? (hash-ref totals 'gateway 0))
       (zero? (hash-ref totals 'forge 0))
       (frame-perception? fp) (hash? anchors)
       (> miners 1) ; physics: leave a mineral income after dispatch
       (bo-front-result? front) (not (bo-front-result-handoff-active? front))
       (not (memq (macro-step-output-posture output) '(defend-worker-rush defend-rush)))
       (not (for/or ([o (in-list (macro-step-output-orders output))])
              (memq (macro-order-kind o) '(build expand))))
       (let* ([pb (bo-front-result-active-playbook front)]
              [st (and (bo-playbook? pb)
                       (findf (lambda (s) (and (eq? (bo-step-kind s) 'build)
                                               (not (eq? (bo-step-target-sym s) 'pylon))))
                              (bo-playbook-steps pb)))]
              [home (hash-ref anchors 'main #f)]
              [nat (hash-ref anchors 'natural #f)])
         (and st (eq? (bo-step-target-sym st) 'gateway)
              (eq? (bo-step-directives-placement
                    (opening-directives 'Protoss (macro-step-input-enemy-race input) pb st))
                   'natural-wall)
              (pair? home) (pair? nat)
              (let ([p (fp-grid-nearest (frame-perception-ally-all-grid fp)
                                        (exact->inexact (car nat)) (exact->inexact (cdr nat))
                                        14.0 ; pro-data: first natural wall cluster in PvZ
                                        #:pred (lambda (e) (eq? (fp-entry-sym e) 'pylon)))])
                (and p (gateway-walk-point input fp p home miners)))))))

(define (gateway-walk-point input fp p home miners)
  (define x (fp-entry-x p))
  (define y (fp-entry-y p))
  (define dx (- (car home) x))
  (define dy (- (cdr home) y))
  (define distance (sqrt (+ (* dx dx) (* dy dy))))
  (define progress (hash-ref (fp-entry-unit p) 'build-progress 0.0))
  (define stand-off 2.0) ; physics: clear the Pylon footprint and Probe radius
  (define trip (/ (- distance stand-off) 3.94)) ; physics: Probe speed in tiles per second
  (define-values (income _) (compute-live-income-rates (sub1 miners) 0))
  (and (> distance 18.0) ; physics: same distant wall as the opening supply walk
       (real? progress) (< 0.0 progress) (<= progress 1.0)
       (<= (* (- 1.0 progress)
              (/ (sc2-tech-node-build-frames (lookup-sc2-tech-node 'pylon)) SC2-FASTER-FPS))
           trip)
       (>= (+ (macro-step-input-minerals input) (* trip income))
           (sc2-tech-node-min-cost (lookup-sc2-tech-node 'gateway)))
       (not (fp-enemy-hostile-near? fp x y))
       (not (fp-enemy-hostile-near? fp (exact->inexact (car home)) (exact->inexact (cdr home))))
       (cons (+ x (* stand-off (/ dx distance))) (+ y (* stand-off (/ dy distance))))))

(define (opening-funded-on-arrival? input reservation distance)
  ;; The first worker to leave the mineral line stops contributing income.
  (define miners (macro-step-input-mineral-harvesters input))
  (define eta (ledger-reservation-eta-fund-sec reservation))
  (and (> miners 1) (positive? eta)
       (<= (* eta (/ miners (sub1 miners)))
           (/ distance (race-worker-speed (macro-step-input-race input))))))

(define (opening-hatchery-walk-due? input output distance)
  ;; Only stage a Drone for a Hatch-first natural the build order is
  ;; already saving for. A move leaves the reservation interruptible.
  (define counts (macro-step-input-total-bldg-counts input))
  (define rs (macro-step-output-reservations output))
  (define fp (macro-step-input-perception input))
  (and (eq? (macro-step-input-race input) 'Zerg)
       (eq? (macro-step-output-posture output) 'macro-expand)
       (= (hash-ref counts 'hatchery 0) 1)
       (= (hash-ref (macro-step-input-ready-bldg-counts input) 'hatchery 0) 1)
       (zero? (hash-ref counts 'spawning-pool 0))
       (not (and (frame-perception? fp) (fp-enemy-near-th-14? fp)))
       (pair? rs)
       (let* ([r (car rs)] [req (ledger-reservation-req r)])
         (and (eq? (ledger-request-controller req) 'bo)
              (eq? (ledger-request-action-kind req) 'expand)
              (eq? (ledger-request-id req) 'hatchery)
              (opening-funded-on-arrival? input r distance)))
       (not (for/or ([ord (in-list (macro-step-output-orders output))])
              (or (eq? (macro-order-kind ord) 'expand)
                  (eq? (macro-order-tier ord) 'T0-survival))))))

(define (opening-supply-walk-due? input output home-x home-y pad)
  (define distance (sqrt (+ (sqr (- (car pad) home-x)) (sqr (- (cdr pad) home-y)))))
  (case (macro-step-input-race input)
    [(Terran)
     ;; A nearby ramp can still take longer to reach than to fund.
     (define rs (macro-step-output-reservations output))
     (and (pair? rs)
          (not (eq? (macro-step-output-posture output) 'defend-worker-rush))
          (eq? (ledger-request-id (ledger-reservation-req (car rs))) 'supply-depot)
          (opening-funded-on-arrival? input (car rs) distance))]
    [(Protoss)
     (and (> distance 18.0) ; physics: distant wall outside the Main
          (or (not (eq? (macro-step-output-posture output) 'cheese-commit))
              (let ([r (opening-pylon-reservation output)])
                (and r (<= (ledger-reservation-eta-fund-sec r)
                           (/ distance (race-worker-speed 'Protoss)))))))]
    [else #f]))

(define (opening-supply-walk-placement race frame supply minerals output override enemy-race)
  (and (memq race '(Terran Protoss))
       (<= frame (SC2-SECONDS->FRAMES 60.0)) ; pro-data: first supply structure only
       (< minerals 100) ; physics: funded builds already dispatch their own worker
       (if (eq? race 'Protoss)
           (and (opening-pylon-reservation output)
                (or (not (eq? (macro-step-output-posture output) 'cheese-commit))
                    (positive? minerals))) ; wait for the first mineral return
           (>= minerals 65)) ; pro-data: opening Depot walk
       (let* ([front (macro-step-output-bo-front output)]
              [protoss? (eq? race 'Protoss)]
              [sym (if protoss? 'pylon 'supply-depot)]
              [pb (cond
                    [protoss? (and (bo-front-result? front)
                                   (not (bo-front-result-handoff-active? front))
                                   (bo-front-result-active-playbook front))]
                    [(symbol? override) (lookup-playbook-by-id override)]
                    [(bo-playbook? override) override]
                    [else (lookup-default-playbook race enemy-race)])]
              [st (and (bo-playbook? pb)
                       (findf (lambda (s)
                                (and (eq? (bo-step-kind s) 'build)
                                     (eq? (bo-step-target-sym s) sym)))
                              (bo-playbook-steps pb)))]
              [dir (if st (bo-step-directives-placement (opening-directives race enemy-race pb st)) 'auto)]
              [trigger (and st (bo-step-trigger st))])
         (and (>= supply (if (and trigger (eq? (bo-trigger-kind trigger) 'supply))
                             (bo-trigger-threshold trigger)
                             14)) ; pro-data: standard 14-supply opener
              (or (not protoss?) (eq? dir 'natural-wall))
              dir))))

;; In 5 TvP and 16 TvZ pro Reaper openings with the natural before the Factory,
;; the median second Depot starts at 111s and 114s respectively. Keep the early
;; ramp wall against unconfirmed Zerg openings and any observed pressure.
(define (reaper-expand-window? pb world scouts scouted-bases)
  (and (bo-playbook? pb)
       (memq (bo-playbook-id pb) '(TvP-REAPER-FE-3RAX-STIM TvZ-REAPER-FE-111-BIO-TANK))
       (= (bo-eval-world-total-bases world) 1) ; physics: before the second Command Center starts
       (case (bo-eval-world-enemy-race world)
         [(Protoss) (< (bo-eval-world-frame world) (SC2-SECONDS->FRAMES 111.0))] ; pro-data: TvP second Depot
         [(Zerg) (and (>= scouted-bases 2) ; physics: verified expansion
                      (< (bo-eval-world-frame world) (SC2-SECONDS->FRAMES 114.0)))] ; pro-data: TvZ second Depot
         [else #f])
       (bo-eval-world-natural-safe? world)
       (not (or (bo-scout-signals-enemy-worker-rush? scouts)
                (bo-scout-signals-enemy-early-pool? scouts)
                (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
                (bo-scout-signals-enemy-cannon-rush? scouts)
                (bo-scout-signals-enemy-1base-allin? scouts)))))

(define (world-with-ledger-commits world ledger)
  (define creqs (if (resource-ledger? ledger) (ledger-committed-requests ledger) '()))
  (if (null? creqs)
      world
      (let-values ([(tbases tbldgs lunits punits pupgs)
                    (for/fold ([tb (bo-eval-world-total-bases world)]
                               [th (bo-eval-world-total-buildings world)]
                               [lu (bo-eval-world-live-units world)]
                               [pu (bo-eval-world-produced-units world)]
                               [up (bo-eval-world-pending-upgrades world)])
                              ([cr (in-list creqs)])
                      (define cid (ledger-request-id cr))
                      (define ckind (ledger-request-action-kind cr))
                      (define ccnt (max 1 (ledger-request-count cr))) ; physics: >=1 committed batch count
                      (case ckind
                        [(expand)
                         (values (+ tb ccnt) (hash-set th cid (+ (ht-int th cid 0) ccnt)) lu pu up)]
                        [(build addon)
                         (values tb (hash-set th cid (+ (ht-int th cid 0) ccnt)) lu pu up)]
                        [(morph-bldg)
                         (define parent-sym
                           (case cid
                             [(warp-gate) 'gateway]
                             [(orbital-command planetary-fortress) 'command-center]
                             [(lair) 'hatchery]
                             [(hive) 'lair]
                             [(greater-spire) 'spire]
                             [else #f]))
                         (define th1 (hash-set th cid (+ (ht-int th cid 0) ccnt)))
                         (define th2
                           (if parent-sym
                               (hash-set th1 parent-sym (max 0 (- (ht-int th1 parent-sym 0) ccnt)))
                               th1))
                         (values tb th2 lu pu up)]
                        [(train morph-unit)
                         (define sc (* ccnt (sc2-unit-spawn-count cid)))
                         (values tb th
                                 (hash-set lu cid (+ (ht-int lu cid 0) sc))
                                 (hash-set pu cid (+ (ht-int pu cid 0) sc))
                                 up)]
                        [(research)
                         (values tb th lu pu (if (memq cid up) up (cons cid up)))]
                        [else (values tb th lu pu up)]))])
        (struct-copy bo-eval-world world
                     [total-bases tbases]
                     [total-buildings tbldgs]
                     [live-units lunits]
                     [produced-units punits]
                     [pending-upgrades pupgs]))))

;; Spores cannot pursue raiders between bases. Once detection is covered,
;; fund the first mobile escort before saving for another Hatchery.
(define (respond-to-banshee-pair! ledger w fp anchors)
  (define ready (bo-eval-world-ready-buildings w))
  (define total (bo-eval-world-total-buildings w))
  (define units (bo-eval-world-live-units w))
  (define (visible-banshee? e)
    (and (eq? (fp-entry-sym e) 'banshee)
         (not (fp-entry-hallucination? e))
         (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))
  (when (and (positive? (count-equivalent-structures ready 'lair))
             (positive? (fp-ally-count fp 'overseer))
             (zero? (+ (count-equivalent-units units 'hydralisk)
                       (count-equivalent-units units 'corruptor)))
             (for/or ([pt (in-list (resolve-inner-home-th-pts fp anchors))])
               (and (>= (fp-grid-count-within (frame-perception-enemy-all-grid fp)
                                              (car pt) (cdr pt) (sqrt BO-HOME-PERIM-18-SQ)
                                              #:include-bldgs? #f #:pred visible-banshee?)
                        2) ; physics: two raiders threatening the same mineral line
                    (fp-grid-ormap-within
                     (frame-perception-ally-all-grid fp) (car pt) (cdr pt)
                     16.0 ; physics: same mineral-line coverage as the static defense planner
                     (lambda (e _d2) (and (eq? (fp-entry-sym e) 'spore-crawler)
                                          (fp-entry-ready-ally? e)))))))
    (define target
      (cond
        [(positive? (count-equivalent-structures ready 'hydralisk-den)) 'hydralisk]
        [(positive? (count-equivalent-structures ready 'spire)) 'corruptor]
        [(zero? (+ (count-equivalent-structures total 'hydralisk-den)
                   (count-equivalent-structures total 'spire))) 'hydralisk-den]
        [else #f]))
    (when target
      (define node (lookup-sc2-tech-node target))
      (ledger-try-commit!
       ledger
       (ledger-request target 'bo 'T0-survival (tech-node-action-kind node)
                       (sc2-tech-node-min-cost node) (sc2-tech-node-gas-cost node)
                       (sc2-tech-node-supply-cost node) (sc2-tech-node-producer-slot node)
                       (tech-node-slot-duration-sec node) 1 #f 'banshee-escort)))))

;; Opening quotas count production even after casualties. During a breach,
;; replace losses up to the smaller of the opening group and the local wave.
;; The live count already includes eggs and this step's ledger commitments.
(define (replace-opening-lings! ledger w pb fp anchors standing-supply)
  (when (and (frame-perception? fp)
             (positive? (ledger-open-slot-count ledger 'larva))
             (positive? (fp-enemy-count fp 'zergling)))
    (define quota
      (for/first ([s (in-list (bo-playbook-steps pb))]
                  #:when (and (eq? (bo-step-target-sym s) 'zergling)
                              (eq? (bo-step-count-basis s) 'produced-or-retire)))
        (bo-step-target-count s)))
    (when (and quota (>= (ht-int (bo-eval-world-produced-units w) 'zergling) quota))
      ;; Only owned bases count. The same grid entry can be within range
      ;; of both Hatcheries when Zerglings run between the mineral lines.
      (define attackers (make-hasheq))
      (for ([pt (in-list (resolve-inner-home-th-pts fp anchors))])
        (fp-grid-for-each-within
         (frame-perception-enemy-ground-grid fp)
         (car pt) (cdr pt) (sqrt BO-HOME-PERIM-18-SQ)
         (lambda (e _d2)
           (when (eq? (fp-entry-sym e) 'zergling) (hash-set! attackers e #t)))))
      (define incoming (hash-count attackers))
      (define node (lookup-sc2-tech-node 'zergling))
      (define spawn (sc2-unit-spawn-count 'zergling))
      (define live (count-equivalent-units (bo-eval-world-live-units w) 'zergling))
      (define target (min incoming quota))
      ;; Credit other standing defenders and the pairs still in eggs.
      (define pending (max 0 (- live (fp-ally-count fp 'zergling))))
      (define covered (+ pending (* spawn (/ standing-supply (sc2-tech-node-supply-cost node)))))
      (define batch (inexact->exact (ceiling (/ (- target (max covered live)) spawn))))
      (when (positive? batch)
        (ledger-try-commit!
         ledger
         (ledger-request 'zergling 'bo 'T0-survival 'train
                         (* batch (sc2-tech-node-min-cost node))
                         (* batch (sc2-tech-node-gas-cost node))
                         (* batch (sc2-tech-node-supply-cost node))
                         (sc2-tech-node-producer-slot node)
                         (tech-node-slot-duration-sec node) batch #f 'replace-opening-lings))))))

(define (step-current-have step world [ledger #f])
  (define w (world-with-ledger-commits world ledger))
  (define sym (bo-step-target-sym step))
  (case (bo-step-kind step)
    [(expand) (bo-eval-world-total-bases w)]
    [(build addon morph)
     (if (memq sym '(orbital-command planetary-fortress lair hive greater-spire))
         (ht-int (bo-eval-world-total-buildings w) sym 0)
         (max (count-equivalent-structures (bo-eval-world-total-buildings w) sym)
              (count-equivalent-units (bo-eval-world-live-units w) sym)))]
    [(research)
     (if (tech-satisfied? sym
                          (bo-eval-world-ready-buildings w)
                          (bo-eval-world-total-buildings w)
                          (bo-eval-world-live-units w)
                          (bo-eval-world-researched-upgrades w)
                          (bo-eval-world-pending-upgrades w)
                          1)
         1
         0)]
    [(train)
     (if (eq? (bo-step-count-basis step) 'produced-or-retire)
         (ht-int (bo-eval-world-produced-units w) sym 0)
         (count-equivalent-units (bo-eval-world-live-units w) sym))]
    [else 0]))

;; Trigger check that also allows reserving a step whose ONLY unmet trigger is a
;; mineral/gas threshold (`'min-at-least` / `'gas-at-least`) once tech prereqs are ready.
(define (step-ready-for-commit-or-reserve? step world)
  (or (bo-step-trigger-ready? step world)
      (and (memq (bo-trigger-kind (bo-step-trigger step)) '(min-at-least gas-at-least))
           (bo-step-prereqs-ready? step world))))

;; True when core opening backbone prerequisites (`cybernetics-core + assimilator + warp-gate-research`,
;; `barracks + orbital-command`, `spawning-pool`) have at least been started.
(define (core-opening-prereqs-satisfied? race world)
  (define tot (bo-eval-world-total-buildings world))
  (define r-upgs (bo-eval-world-researched-upgrades world))
  (define p-upgs (bo-eval-world-pending-upgrades world))
  (case race
    [(Protoss)
     (and (> (count-equivalent-structures tot 'cybernetics-core) 0)
          (> (count-equivalent-structures tot 'assimilator) 0)
          (or (not (not (memq 'warp-gate-research r-upgs)))
              (not (not (memq 'warp-gate-research p-upgs)))))]
    [(Terran)
     (and (> (count-equivalent-structures tot 'barracks) 0)
          (> (count-equivalent-structures tot 'orbital-command) 0))]
    [else
     (> (count-equivalent-structures tot 'spawning-pool) 0)]))

(define BO-WR-POSTURE-LATCH-MAX-TRIG-FR 2464) ; pro-data: <= 110.0s (2464f) early worker-rush trigger window
(define BO-WR-POSTURE-LATCH-HOLD-FRAMES  336) ; pro-data: >= 15.0s (336f) defend-worker-rush anti-flicker hold
(define BO-WORKER-RUSH-MAX-FRAME        4704) ; pro-data: < 3:30 (4704f) early-game worker-rush hard horizon
(define BO-WORKER-RUSH-MAX-COMBAT-SUP    4.0) ; pro-data: <= 4.0 enemy combat army supply pure worker-rush gate
(define BO-WORKER-RUSH-FORT-EXCLUSION-SQ 900.0) ; physics: 30.0t^2 forward PF/Bunker/Tank exclusion radius
(define BO-ST-WR-LATCH-UNTIL-HT (make-weak-hasheq))

(define (bo-all-own-th-pts fp [anchors-xy #f])
  (define ths (if (frame-perception? fp) (frame-perception-ally-ths fp) '()))
  (define pts
    (for/list ([th (in-list ths)]
               #:when (and (hash? th)
                           (real? (hash-ref th 'x #f))
                           (real? (hash-ref th 'y #f))))
      (cons (exact->inexact (hash-ref th 'x 0.0))
            (exact->inexact (hash-ref th 'y 0.0)))))
  (if (pair? pts)
      pts
      (resolve-inner-home-th-pts fp anchors-xy)))

(define (bo-enemy-fortification-within-30t-of-bases? fp [anchors-xy #f])
  (and (frame-perception? fp)
       (let ([th-pts (bo-all-own-th-pts fp anchors-xy)])
         (and (pair? th-pts)
              (let* ([grid (frame-perception-enemy-all-grid fp)]
                     [entries (spatial-grid-entries grid)]
                     [n (spatial-grid-count grid)])
                (for/or ([i (in-range n)])
                  (define e (vector-ref entries i))
                  (and (memq (fp-entry-sym e) '(planetary-fortress bunker siege-tank siege-tank-sieged))
                       (let ([ex (fp-entry-x e)]
                             [ey (fp-entry-y e)])
                         (for/or ([pt (in-list th-pts)])
                           (<= (+ (sqr (- ex (car pt))) (sqr (- ey (cdr pt))))
                               BO-WORKER-RUSH-FORT-EXCLUSION-SQ))))))))))

(define (bo-enemy-combat-army-supply fp sum sig)
  (define vis-sup
    (if (frame-perception? fp)
        (let* ([grid (frame-perception-enemy-all-grid fp)]
               [entries (spatial-grid-entries grid)]
               [n (spatial-grid-count grid)])
          (for/sum ([i (in-range n)])
            (define e (vector-ref entries i))
            (if (fp-entry-combat? e)
                (exact->inexact (fp-entry-sup e))
                0.0)))
        0.0))
  (define owm-sup
    (exact->inexact
     (max (if sig (owm-control-signals-believed-army-supply sig) 0)
          (if sum (opponent-world-summary-believed-total-army-supply sum) 0))))
  (max vis-sup owm-sup))

(define (bo-early-worker-rush-gate-ok? frame fp sum sig [anchors-xy #f])
  (and (< frame BO-WORKER-RUSH-MAX-FRAME)
       (<= (bo-enemy-combat-army-supply fp sum sig) BO-WORKER-RUSH-MAX-COMBAT-SUP)
       (not (bo-enemy-fortification-within-30t-of-bases? fp anchors-xy))))

(define (resolve-cheese-followup-pb cheese-pb race enemy-race)
  (define cm (and (bo-playbook? cheese-pb) (bo-playbook-cheese-meta cheese-pb)))
  (define fu-id (and cm (bo-cheese-meta-followup-build-id cm)))
  (define static-fu (and fu-id (lookup-playbook-by-id fu-id)))
  (define match-def (lookup-default-playbook race enemy-race))
  (define known-er? (and (memq enemy-race '(Zerg Terran Protoss)) #t))
  (if (and static-fu
           (or (not known-er?)
               (eq? (bo-playbook-matchup static-fu) (bo-playbook-matchup match-def))))
      static-fu
      match-def))

;; Returns `(values status proxy-xy)` where `status` is `'ready | 'wait-warping | 'need-proxy-pylon | 'fallback-home`
;; for Protoss Pylon-powered structures with `#:placement 'proxy`:
;;   - Never falls back > 28t to Main/Natural Pylons while proxy is active (< 210.0s).
;;   - Defers cleanly (`'wait-warping`) while an allied Pylon within 24.0t of proxy anchor is warping in.
;;   - Requests a proxy Pylon (`'need-proxy-pylon`) when 0 ready/warping Pylons exist near proxy before 210.0s
;;     (e.g. if supply-governor placed Pylon #2 at home, preventing permanent wait-warping deadlock, #5186054).
;;   - Only falls back (`'fallback-home`) if neither ready nor warping Pylon is within 24.0t and sec >= 210.0s.
(define (resolve-protoss-proxy-power-status race eff-sym raw-placement anchors fp sec rdy tot pb)
  (cond
    [(not (and (eq? race 'Protoss)
               (eq? raw-placement 'proxy)
               (sc2-structure-requires-pylon-power? eff-sym)))
     (values 'ready #f)]
    [else
     (define raw-pxy (and (hash? anchors) (hash-ref anchors 'proxy #f)))
     (define main-xy (and (hash? anchors) (hash-ref anchors 'main #f)))
     (define nat-xy (and (hash? anchors) (hash-ref anchors 'natural #f)))
     (define mx (if (and (pair? main-xy) (real? (car main-xy))) (exact->inexact (car main-xy)) 32.0)) ; physics: 32.0t default main X
     (define my (if (and (pair? main-xy) (real? (cdr main-xy))) (exact->inexact (cdr main-xy)) 32.0)) ; physics: 32.0t default main Y
     (define nx (if (and (pair? nat-xy) (real? (car nat-xy))) (exact->inexact (car nat-xy)) 52.0)) ; physics: 52.0t default nat X
     (define ny (if (and (pair? nat-xy) (real? (cdr nat-xy))) (exact->inexact (cdr nat-xy)) 32.0)) ; physics: 32.0t default nat Y
     (define proxy-xy
       (cond
         [(and (pair? raw-pxy) (real? (car raw-pxy)) (real? (cdr raw-pxy)))
          (cons (exact->inexact (car raw-pxy)) (exact->inexact (cdr raw-pxy)))]
         [(frame-perception? fp)
          (define ag (frame-perception-ally-all-grid fp))
          (define av (spatial-grid-entries ag))
          (for/or ([i (in-range (spatial-grid-count ag))])
            (define ae (vector-ref av i))
            (and (memq (fp-entry-sym ae) '(pylon warp-prism-phasing))
                 (> (+ (sqr (- (fp-entry-x ae) mx)) (sqr (- (fp-entry-y ae) my))) 784.0) ; physics: >28.0t^2 from Main
                 (> (+ (sqr (- (fp-entry-x ae) nx)) (sqr (- (fp-entry-y ae) ny))) 784.0) ; physics: >28.0t^2 from Natural
                 (cons (fp-entry-x ae) (fp-entry-y ae))))]
         [else #f]))
     (cond
       [(and (frame-perception? fp) proxy-xy)
        (define agrid (frame-perception-ally-all-grid fp))
        (define px (car proxy-xy))
        (define py (cdr proxy-xy))
        (define ready-24?
          (fp-grid-ormap-within
           agrid px py 24.0 ; physics: 24.0t proxy Pylon power zone
           (lambda (e _d2)
             (and (memq (fp-entry-sym e) '(pylon warp-prism-phasing))
                  (let* ([uh (fp-entry-unit e)]
                         [bp (and (hash? uh) (hash-ref uh 'build-progress (hash-ref uh 'build_progress 1.0)))])
                    (or (not (real? bp)) (>= (exact->inexact bp) SC2-BUILD-COMPLETE-PROGRESS)))))
           #:include-bldgs? #t))
        (define warping-24?
          (fp-grid-ormap-within
           agrid px py 24.0 ; physics: 24.0t warping proxy Pylon wait zone
           (lambda (e _d2)
             (and (eq? (fp-entry-sym e) 'pylon)
                  (let* ([uh (fp-entry-unit e)]
                         [bp (and (hash? uh) (hash-ref uh 'build-progress (hash-ref uh 'build_progress 1.0)))])
                    (and (real? bp) (< (exact->inexact bp) SC2-BUILD-COMPLETE-PROGRESS)))))
           #:include-bldgs? #t))
        (cond
          [ready-24?        (values 'ready proxy-xy)]
          [warping-24?      (values 'wait-warping proxy-xy)]
          [(>= sec 210.0)   (values 'fallback-home #f)] ; pro-data: >=210.0s explicit proxy abandonment fallback
          [else             (values 'need-proxy-pylon proxy-xy)])]
       [(and (bo-playbook? pb)
             (< sec 210.0) ; pro-data: <210.0s active proxy window
             (< (count-equivalent-structures rdy 'pylon) (count-equivalent-structures tot 'pylon))
             (for/or ([s (in-list (bo-playbook-steps pb))])
               (and (eq? (bo-step-target-sym s) 'pylon)
                    (eq? (bo-step-directives-placement (bo-step-directives s)) 'proxy))))
        (values 'wait-warping proxy-xy)]
       [else
        (values 'ready proxy-xy)])]))

;; Adds a single-step structure refusal to the fresh per-step `ledger` without mutating caller hashes.
(define (ledger-add-step-refusal! ledger sym)
  (define cur (resource-ledger-physical-refusals ledger))
  (define next
    (cond
      [(hash? cur)
       (if (immutable? cur)
           (hash-set cur sym #t)
           (hash-set (for/hasheq ([(k v) (in-hash cur)]) (values k v)) sym #t))]
      [(list? cur) (cons sym cur)]
      [else (hasheq sym #t)]))
  (set-resource-ledger-physical-refusals! ledger next))

(define (run-bo-executor! st ledger input world raw-scouts)
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (owm-build-control-signals owm))
  (define anchors-wr-gate (macro-step-input-anchors-xy input))
  (define wr-early-gate-ok?
    (bo-early-worker-rush-gate-ok? frame fp sum sig anchors-wr-gate))
  (define prev-wr-until (hash-ref BO-ST-WR-LATCH-UNTIL-HT st -1))
  (when (or (not wr-early-gate-ok?)
            (and (> prev-wr-until 0) (< frame (- prev-wr-until BO-WR-POSTURE-LATCH-HOLD-FRAMES))))
    (hash-remove! BO-ST-WR-LATCH-UNTIL-HT st))
  (when (and wr-early-gate-ok?
             (<= frame BO-WR-POSTURE-LATCH-MAX-TRIG-FR)
             (bo-scout-signals-enemy-worker-rush? raw-scouts))
    (hash-set! BO-ST-WR-LATCH-UNTIL-HT st
               (max (hash-ref BO-ST-WR-LATCH-UNTIL-HT st -1)
                    (+ frame BO-WR-POSTURE-LATCH-HOLD-FRAMES))))
  (define raw-air-cloak? (bo-scout-enemy-air-or-cloak-tech? raw-scouts))
  (define scouts
    (cond
      [(and (not wr-early-gate-ok?) (bo-scout-signals-enemy-worker-rush? raw-scouts))
       (register-bo-scout-air-or-cloak-tech!
        (struct-copy bo-scout-signals raw-scouts [enemy-worker-rush? #f])
        raw-air-cloak?)]
      [(and wr-early-gate-ok?
            (not (bo-scout-signals-enemy-worker-rush? raw-scouts))
            (<= frame (hash-ref BO-ST-WR-LATCH-UNTIL-HT st -1)))
       (register-bo-scout-air-or-cloak-tech!
        (struct-copy bo-scout-signals raw-scouts [enemy-worker-rush? #t])
        raw-air-cloak?)]
      [else raw-scouts]))

  ;; 1. Initialize per-match playbook + Law E immediate cheese-override release & deflection graduation
  (define cur-active-pb (macro-engine-state-active-playbook st))
  (define was-uninitialized? (not (bo-playbook? cur-active-pb)))
  (define ovr-pb (macro-step-input-override-playbook input))
  (define (playbook-direct-targets src-pb)
    (if (not (bo-playbook? src-pb))
        '()
        (let* ([cm (bo-playbook-cheese-meta src-pb)]
               [br-ids (for/list ([br (in-list (bo-playbook-branches src-pb))]
                                  #:when (eq? (bo-branch-rule-action-kind br) 'switch-playbook))
                         (bo-branch-rule-target-build-id br))])
          (if (and cm (bo-cheese-meta-followup-build-id cm))
              (cons (bo-cheese-meta-followup-build-id cm) br-ids)
              br-ids))))
  (define (playbook-can-transition-to? src-pb dst-pb)
    (and (bo-playbook? src-pb)
         (bo-playbook? dst-pb)
         (let ([dst-id (bo-playbook-id dst-pb)]
               [t1 (playbook-direct-targets src-pb)])
           (or (not (not (memq dst-id t1)))
               (for/or ([mid-id (in-list t1)])
                 (define mid-pb (lookup-playbook-by-id mid-id))
                 (and (bo-playbook? mid-pb)
                      (not (not (memq dst-id (playbook-direct-targets mid-pb))))))))))
  ;; Law E.1: Whenever `override-playbook` transitions from cheese to `#f` or to a macro followup playbook
  ;; while `cur-active-pb` still holds a cheese playbook, immediately graduate to the followup playbook!
  (define override-released-cheese?
    (and (bo-playbook? cur-active-pb)
         (bo-cheese-meta? (bo-playbook-cheese-meta cur-active-pb))
         (or (not (bo-playbook? ovr-pb))
             (not (bo-cheese-meta? (bo-playbook-cheese-meta ovr-pb))))))
  (define prelim-pb
    (cond
      [override-released-cheese?
       (set-macro-engine-state-bo-branched-reason! st 'cheese-fallback-followup)
       (set-macro-engine-state-bo-handoff-active?! st #f)
       (if (bo-playbook? ovr-pb)
           ovr-pb
           (resolve-cheese-followup-pb cur-active-pb race enemy-race))]
      [(and (bo-playbook? ovr-pb)
            (bo-playbook? cur-active-pb)
            (macro-engine-state-bo-branched-reason st)
            (playbook-can-transition-to? ovr-pb cur-active-pb))
       cur-active-pb]
      [(bo-playbook? ovr-pb)
       ovr-pb]
      [(and (bo-playbook? cur-active-pb)
            (not (bo-cheese-meta? (bo-playbook-cheese-meta cur-active-pb)))
            (memq (macro-engine-state-bo-branched-reason st)
                  '(cheese-fallback-followup cheese-deflected-followup cheese-rush-defend enemy-air-or-cloak-tech?))
            (memq enemy-race '(Zerg Terran Protoss))
            (let ([def-pb (lookup-default-playbook race enemy-race)])
              (not (eq? (bo-playbook-matchup cur-active-pb) (bo-playbook-matchup def-pb)))))
       (set-macro-engine-state-bo-handoff-active?! st #f)
       (lookup-default-playbook race enemy-race)]
      [(bo-playbook? cur-active-pb)
       cur-active-pb]
      [else
       (lookup-default-playbook race enemy-race)]))

  ;; Law E.2: Continuous Damage-vs-Deficit Cheese Deflection Inequality:
  ;; Graduate out of cheese whenever `t >= hit_min_sec + 45s` AND
  ;; `(est_enemy_w - ally_w) - 2.5 * enemy_w_killed >= 10` AND `ally_army < 1.15 * believed_enemy_army`.
  (define prelim-cm (and (bo-playbook? prelim-pb) (bo-playbook-cheese-meta prelim-pb)))
  (define ally-army-val
    (if (frame-perception? fp)
        (exact->inexact (fp-ally-army-val fp))
        (* 75.0 (max 0.0 (exact->inexact (- (bo-eval-world-supply-used world)
                                            (bo-eval-world-workers world))))))) ; physics: ~75 val/supply fallback
  (define bel-enemy-army-val
    (max (if (frame-perception? fp) (exact->inexact (fp-enemy-visible-army-val fp)) 0.0)
         (exact->inexact (owm-control-signals-believed-army-value sig))
         (exact->inexact (if sum (opponent-world-summary-believed-total-army-value sum) 0))
         (* 75.0 (exact->inexact (max (owm-control-signals-believed-army-supply sig)
                                      (if sum (opponent-world-summary-believed-total-army-supply sum) 0))))))
  (define anchors-bo (macro-step-input-anchors-xy input))
  (define enemy-rush-post
    (max (if (and (hash? anchors-bo) (real? (hash-ref anchors-bo 'rush-posterior #f)))
             (exact->inexact (hash-ref anchors-bo 'rush-posterior 0.0))
             0.0)
         (let ([rf (owm-inferred-proxy-rush-floor owm)])
           (if (real? rf) (exact->inexact rf) 0.0))
         (if sum (exact->inexact (opponent-world-summary-rush-posterior-floor sum)) 0.0)
         (if (or (bo-scout-signals-enemy-worker-rush? scouts)
                 (bo-scout-signals-enemy-cannon-rush? scouts)
                 (and (bo-scout-signals-enemy-early-pool? scouts) (< frame BO-EARLY-POOL-DEFENSE-END))) ; pro-data: <= 3:20 early pool rush signal
             0.90 ; governor-param: 0.90 confirmed early scout rush posterior floor
             0.0)))
  (define standing-combat-sup
    (if (frame-perception? fp)
        (exact->inexact (fp-ally-army-supply fp))
        (max 0.0 (exact->inexact (- (bo-eval-world-supply-used world)
                                    (bo-eval-world-workers world))))))
  (define imm-reach-sup
    (exact->inexact
     (max (owm-control-signals-imminent-reachable-supply sig)
          (if sum (opponent-world-summary-imminent-reachable-supply sum) 0))))
  (define enemy-rush-emergency-hold?
    (and (>= frame 2240) ; pro-data: >= 1:40 (2240f @ 22.4fps) early rush confirmation horizon
         (>= enemy-rush-post 0.88) ; governor-param: >= 0.88 Bayesian enemy rush posterior threshold
         (< standing-combat-sup (max 8.0 (* 0.80 imm-reach-sup))))) ; physics: < max(8.0, 0.80 * imminent_reachable_supply) defender deficit
  ;; Law E.2b: Greedy 2-Base / Late-Spike Cheese Emergency Rush Graduation:
  ;; Any cheese playbook with spike `hit_min_sec >= 200.0s` (or >= 2 TownHalls started/ready on non-early-rush)
  ;; immediately suspends greedy `cheese-commit` to `defend-rush` when `enemy_rush_post >= 0.88` past `1:40`,
  ;; while genuine 1-base early rush playbooks (`< 200s` spike) keep committing cleanly!
  (define conf-eb-grad
    (max 1
         (owm-control-signals-confirmed-bases sig)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)
         (if (frame-perception? fp) (length (frame-perception-enemy-ths fp)) 0)))
  (define e-ling-grad
    (max (if (frame-perception? fp) (fp-enemy-count fp 'zergling) 0)
         (if sum (ht-int (opponent-world-summary-known-unit-counts sum) 'zergling) 0)))
  (define-values (hv34-grad _hv18-grad _hs34-grad rht-grad?)
    (fp-inner-home-threat-values fp anchors-bo))
  (define CROSS-REACTIVE-PB-IDS
    '(ZvX-ANTI-EARLY-RUSH PvT-ANTI-1BASE-PROXY TvX-ANTI-PROXY-BUNKER-TANK))
  (define std-macro-pb
    (if (and (bo-playbook? ovr-pb)
             (not (bo-cheese-meta? (bo-playbook-cheese-meta ovr-pb)))
             (not (memq (bo-playbook-id ovr-pb) CROSS-REACTIVE-PB-IDS)))
        ovr-pb
        (lookup-default-playbook race enemy-race)))
  (define early-pool-cleared-peaceful-bo?
    (and (>= conf-eb-grad 2) ; physics: >= 2 confirmed enemy TownHalls
         (or (and (eq? enemy-race 'Zerg)
                  (< e-ling-grad 4) ; pro-data: < 4 enemy Zerglings seen (peaceful Pool-first / Hatch-first)
                  (not (owm-early-pool-latched? owm))
                  (not (owm-control-signals-early-pool-latched? sig)))
             (and (eq? race 'Zerg)
                  (memq enemy-race '(Protoss Terran))))
         (not (bo-scout-signals-enemy-worker-rush? scouts))
         (not (bo-scout-signals-enemy-cannon-rush? scouts))
         (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))
         (not (bo-scout-signals-enemy-1base-allin? scouts))
         (not rht-grad?)))
  (define post-rush-stabilized-bo?
    (and (>= sec 270.0) ; pro-data: >= 4:30 post-opening stabilization releases temporary reactive lock
         (>= (bo-eval-world-ready-bases world) 2)
         (not rht-grad?)
         (not enemy-rush-emergency-hold?)
         (not (bo-scout-signals-enemy-worker-rush? scouts))
         (>= standing-combat-sup (max 8.0 (* 0.85 imm-reach-sup))))) ; physics: >= 0.85x reachable parity
  (define reactive-deescalate-to-macro?
    (and (bo-playbook? prelim-pb)
         (memq (bo-playbook-id prelim-pb) CROSS-REACTIVE-PB-IDS)
         (not (and (bo-playbook? ovr-pb) (eq? (bo-playbook-id ovr-pb) (bo-playbook-id prelim-pb))))
         (or post-rush-stabilized-bo?
             (and (or early-pool-cleared-peaceful-bo?
                      (and (memq (bo-playbook-id prelim-pb) '(PvT-ANTI-1BASE-PROXY TvX-ANTI-PROXY-BUNKER-TANK))
                           (>= conf-eb-grad 2) ; physics: >= 2 confirmed enemy bases cancels 1-base anti-proxy hold
                           (not rht-grad?)))
                  (not (bo-scout-signals-enemy-worker-rush? scouts))
                  (not (bo-scout-signals-enemy-cannon-rush? scouts))
                  (not (bo-scout-signals-enemy-early-pool? scouts))
                  (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))
                  (not (bo-scout-signals-enemy-1base-allin? scouts))
                  (not (bo-scout-signals-enemy-1base-double-gas? scouts))))))
  (define (early-proxy? cm)
    (and (bo-cheese-meta? cm)
         (not (memq (bo-cheese-meta-proxy-kind cm) '(none nydus-main)))
         (<= (exact->inexact (bo-cheese-meta-proxy-dispatch-sec cm)) BO-VC-PROXY-DISPATCH-MAX-S)
         (pair? (bo-cheese-meta-proxy-buildings cm))))
  (define home-pts (if (frame-perception? fp) (resolve-inner-home-th-pts fp anchors-bo) '()))
  (define-values (home-invade-combat-cnt lone-intruder) (inner-home-intruders fp home-pts))
  (define init-crossed-combat-low?
    (or (not (frame-perception? fp))
        (< (fp-crossed-enemy-combat-val owm fp) BO-EARLY-ATTACK-MIN-VAL)))
  (define no-proxy-attack-contact?
    (and (not rht-grad?)
         (= home-invade-combat-cnt 0)
         (not (bo-scout-signals-enemy-worker-rush? scouts))
         (not (bo-scout-signals-enemy-cannon-rush? scouts))
         init-crossed-combat-low?
         (not (and (frame-perception? fp)
                   (frame-perception-threat-summary fp)
                   (threat-summary-proxy? (frame-perception-threat-summary fp))))))
  (define bel-eprod-grad
    (max (owm-control-signals-production-facility-count sig)
         (if sum (opponent-world-summary-production-facility-count sum) 0)))
  (define hit-ht (and (bo-cheese-meta? prelim-cm) (bo-cheese-meta-hit-trigger prelim-cm)))
  (define prelim-hit-min-sec
    (if (hash? hit-ht)
        (exact->inexact (hash-ref hit-ht 'min-sec 150.0)) ; pro-data: 150.0s default hit timing
        150.0))
  (define sig-unit (and (hash? hit-ht) (hash-ref hit-ht 'key-unit-req #f)))
  ;; Seeing both Assimilators can raise the rush estimate before we see the
  ;; natural Nexus. Only discount it if all observed production is at home.
  ;; The frontier guard runs too late to prevent an emergency transition.
  (define passive-protoss-double-gas?
    (and (eq? enemy-race 'Protoss)
         (early-proxy? prelim-cm)
         (frame-perception? fp)
         (= conf-eb-grad 1)
         sum
         (>= (opponent-world-summary-confirmed-geysers sum) 2) ; physics: both main geysers
         (<= 1 bel-eprod-grad 2) ; pro-data: ordinary one- or two-Gate opening
         (= (owm-home-prod-count owm) (opponent-world-summary-production-facility-count sum))
         (positive? (owm-home-prod-count owm))
         no-proxy-attack-contact?
         (or (< frame BO-VC-PRE-SPAWN-PROXY-GRACE-FR)
             (and (< frame (proxy-hit-grace-end prelim-hit-min-sec))
                  (forward-producer-started? fp anchors-bo prelim-cm sig-unit)))))
  (define cheese-rush-emergency-grad?
    (and (bo-cheese-meta? prelim-cm)
         enemy-rush-emergency-hold?
         (not passive-protoss-double-gas?)
         (not early-pool-cleared-peaceful-bo?)
         (or (>= prelim-hit-min-sec 200.0) ; pro-data: late timing cannot race a 1:40 rush
             (and (>= (bo-eval-world-total-bases world) 2)
                  (>= prelim-hit-min-sec 160.0))))) ; pro-data: defend a second base on later timings
  (define kb-grad (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define ku-grad (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define (ebldg-grad sym)
    (max (if (frame-perception? fp) (fp-enemy-count fp sym) 0) (ht-int kb-grad sym 0)))
  (define (eunit-grad sym)
    (max (if (frame-perception? fp) (fp-enemy-count fp sym) 0) (ht-int ku-grad sym 0)))
  (define ew-killed-grad
    (max (owm-control-signals-workers-killed sig)
         (if sum (opponent-world-summary-workers-killed sum) 0)))
  (define est-eg-grad
    (max (owm-estimated-enemy-gases owm)
         (if sum (opponent-world-summary-confirmed-geysers sum) 0)))
  (define enemy-air-or-cloak-tech-grad?
    (or (bo-scout-enemy-air-or-cloak-tech? scouts)
        (collect-enemy-air-or-cloak-tech? owm sum fp anchors-bo)))
  (define cheese-committed-bo?
    (and (hash? anchors-bo) (eq? (hash-ref anchors-bo 'cheese-committed? #f) #t)))
  (define local-air-scout?
    (and cheese-committed-bo? (eq? race 'Zerg) (bo-cheese-meta? prelim-cm)
         (>= (bo-eval-world-ready-bases world) 2)
         lone-intruder
         (not (bo-scout-signals-enemy-worker-rush? scouts))
         (not (bo-scout-signals-enemy-cannon-rush? scouts))
         (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))
         (covered-phoenix-at-home? fp home-pts lone-intruder hv34-grad)))
  (define cheese-post-commit-sec-bo
    (if (and (hash? anchors-bo) (real? (hash-ref anchors-bo 'cheese-post-commit-sec #f)))
        (exact->inexact (hash-ref anchors-bo 'cheese-post-commit-sec))
        99999.0)) ; physics: unprovided post-commit sec sentinel
  (define attack-force-wiped-bo?
    (and cheese-committed-bo? (< ally-army-val 150.0))) ; physics: <150M+G army value means committed force wiped
  (define vc-commit-hold-bo?
    (and cheese-committed-bo?
         (< cheese-post-commit-sec-bo 35.0) ; pro-data: >=35.0s post-commit execution window before bailout
         (or local-air-scout? (not rht-grad?))
         (not attack-force-wiped-bo?)))
  ;; Live production counts include queued units. Prefer the runtime's
  ;; observation history when present. Simulations can supply counts alone.
  (define sig-unit-ready?
    (or (not sig-unit) cheese-committed-bo?
        (if (and (hash? anchors-bo) (hash-has-key? anchors-bo 'cheese-signature-spawned?))
            (hash-ref anchors-bo 'cheese-signature-spawned?)
            (or (> (ht-int (bo-eval-world-produced-units world) sig-unit 0) 0)
                (> (count-equivalent-units (bo-eval-world-live-units world) sig-unit) 0)))))
  (define vc-grad-min-sec-bo (+ prelim-hit-min-sec 40.0)) ; pro-data: +40.0s post-hit-trigger graduation floor
  (define scouted-cheese-countered?
    (and (bo-cheese-meta? prelim-cm)
         (bo-playbook? prelim-pb)
         (or (and (playbook-ground-only-cheese? prelim-pb)
                  enemy-air-or-cloak-tech-grad?)
             (and (not vc-commit-hold-bo?)
                  (case (bo-playbook-id prelim-pb)
               [(tvt-proxy-2rax-reaper)
                (or (and (<= conf-eb-grad 1)
                         (or (bo-scout-signals-enemy-1base-double-gas? scouts)
                             (>= est-eg-grad 2)) ; physics: 1-base 2-Refinery tech opening
                         (> (+ (ebldg-grad 'factory) (ebldg-grad 'starport)) 0))
                    (and (>= sec 145.0) ; pro-data: >= 2:25 enemy fast-expand or multi-Rax Marine flood pivots to Home Bunker + Factory
                         (or (and (>= conf-eb-grad 2) ; physics: >= 2 confirmed enemy bases (fast expand)
                                  (or (>= (eunit-grad 'marine) 6) ; pro-data: >= 6 Marines holding 2 bases
                                      (> (ebldg-grad 'bunker) 0)
                                      (>= sec 175.0))) ; pro-data: >= 2:55 confirmed 2-base opponent pivots to Factory + Natural CC
                             (>= (ebldg-grad 'barracks) 3) ; pro-data: >= 3 enemy Barracks pure-Marine flood
                             (>= (eunit-grad 'marine) 8))) ; pro-data: >= 8 enemy Marines shuts down proxy Reaper harass
                    (and (>= sec 190.0) ; pro-data: >= 3:10 (190s) zero-kill Reaper proxy shut down by Bunker/Hellion/Factory
                         (<= ew-killed-grad 0)
                         (> (+ (ebldg-grad 'bunker) (ebldg-grad 'factory) (ebldg-grad 'starport)
                               (eunit-grad 'hellion) (eunit-grad 'siege-tank)
                               (eunit-grad 'siege-tank-sieged) (eunit-grad 'cyclone))
                            0)))]
               [(tvp-proxy-2rax-marauder)
                (or (> (ebldg-grad 'photon-cannon) 0)
                    (> (eunit-grad 'void-ray) 0)
                    (and (>= conf-eb-grad 2) ; physics: 2-base Protoss defensive hold
                         (> (+ (ebldg-grad 'shield-battery) (eunit-grad 'immortal) (eunit-grad 'void-ray)) 0)
                         (or (>= sec 150.0) ; pro-data: >= 2:30 2-base Battery/Immortal defense holds 19-SCV Marauder proxy
                             (and (>= sec 120.0) (<= ew-killed-grad 0)))))] ; pro-data: >= 2:00 early 2-base Battery with 0 kills
               [(tvz-proxy-2rax-bunker)
                ;; W62-P0-1B (#5187913/#5187911): Bail out cleanly by 2:15..2:30 when Zerg holds 2-base
                ;; natural with 0 worker kills so Terran hits <=2:35 Natural CC and <=3:10 Factory.
                (and (>= sec 135.0) ; pro-data: >= 2:15 (135s) post-2Rax arrival horizon
                     (<= ew-killed-grad 0) ; physics: 0 confirmed enemy worker kills
                     (>= conf-eb-grad 2) ; physics: Zerg holding >= 2 confirmed bases
                     (or (> (+ (eunit-grad 'queen) (ebldg-grad 'spine-crawler)
                               (ebldg-grad 'roach-warren) (ebldg-grad 'baneling-nest))
                            0)
                         (>= (eunit-grad 'zergling) 6) ; pro-data: >= 6 Zerglings defending natural
                         (>= sec 150.0)))] ; pro-data: >= 2:30 (150s) zero-kill 2-base hold pivots to Natural CC + Factory
               [(tvp-1base-2gas-cyclone)
                (and (>= conf-eb-grad 2) ; physics: opponent stabilized on >= 2 confirmed bases
                     (<= ew-killed-grad 1) ; pro-data: <= 1 worker kill means 1-base Cyclone did not break economy
                     (< ally-army-val (* BO-VC-PZ-WIPE-RATIO (max 250.0 bel-enemy-army-val))) ; physics: < 1.60x army wipe parity
                     (or (>= sec vc-grad-min-sec-bo) ; pro-data: >= 255.0s (hit-min+40s) post-Cyclone-spike bailout
                         (and (>= sec 215.0) ; pro-data: >= 3:35 hit window facing Battery/Cannon/Immortal 2-base hold
                              (> (+ (ebldg-grad 'shield-battery)
                                    (ebldg-grad 'photon-cannon)
                                    (eunit-grad 'immortal))
                                 0))))]
               [(pvp-proxy-robo-immortal)
                (and (>= sec vc-grad-min-sec-bo) ; pro-data: >= 265.0s (hit-min+40s) post-Immortal-spike stabilization check
                     (>= conf-eb-grad 2) ; physics: opponent stabilized on >= 2 confirmed bases
                     (<= ew-killed-grad 3) ; pro-data: <= 3 worker kills means proxy Robo did not break economy
                     (< ally-army-val (* BO-VC-PZ-WIPE-RATIO (max 250.0 bel-enemy-army-val))))] ; physics: < 1.60x army wipe parity
               [(pvt-proxy-stargate-voidray)
                ;; W74: Let Void Ray #1/#2 execute full hit window (>= hit-min+40s = 230s), then graduate cleanly
                ;; into 2-base macro if Terran stabilized with Bunker/Turret/Cyclone/8+ Marines and <=1 SCV killed.
                (and (>= sec vc-grad-min-sec-bo) ; pro-data: >= 230.0s (hit-min+40s) post-VoidRay-spike stabilization check
                     (<= ew-killed-grad 1) ; pro-data: <= 1 SCV killed means proxy Stargate did not break economy
                     (< ally-army-val (* BO-VC-PZ-WIPE-RATIO (max 250.0 bel-enemy-army-val))) ; physics: < 1.60x army wipe parity
                     ;; A second base or a Bunker alone does not prove
                     ;; the first air attack failed while it is training.
                     (or (and (or sig-unit-ready?
                                  (zero? (count-equivalent-units (bo-eval-world-live-units world) 'void-ray)))
                              (or (>= conf-eb-grad 2) (> (ebldg-grad 'bunker) 0)))
                         (> (+ (ebldg-grad 'missile-turret)
                               (eunit-grad 'cyclone) (eunit-grad 'viking-fighter))
                            0)
                         (>= (eunit-grad 'marine) 8)))] ; pro-data: >= 8 Marines + AA defense holds proxy Void Ray
               [(pvt-proxy-4gate-zealot-stalker)
                ;; W74: Graduate cleanly out of 16-Probe 4-Gate if Terran holds >=2 bases with Bunker/Tank/Hellion/8+ Marines.
                (and (>= sec vc-grad-min-sec-bo) ; pro-data: >= 185.0s (hit-min+40s) post-Zealot-flood stabilization check
                     (<= ew-killed-grad 2) ; pro-data: <= 2 SCVs killed means 4-Gate did not break economy
                     (< ally-army-val (* BO-VC-PZ-WIPE-RATIO (max 250.0 bel-enemy-army-val))) ; physics: < 1.60x army wipe parity
                     (or (>= conf-eb-grad 2)
                         (> (+ (ebldg-grad 'bunker) (eunit-grad 'hellion)
                               (eunit-grad 'siege-tank) (eunit-grad 'siege-tank-sieged))
                            0)
                         (>= (eunit-grad 'marine) 8)))] ; pro-data: >= 8 Marines / Bunker holds gasless Zealots
               [(zvt-26d-roach-ravager-bust)
                ;; W62-P0-1B + W66-P0-2: Respect spec-hit-min-sec + 40.0s runway before lifting
                ;; 26-Drone bust so Ravager wave actually hits before graduating to 3-base macro.
                (and (>= sec (max 225.0 vc-grad-min-sec-bo)) ; pro-data: max(3:45, hit-min+40s) post-hit bust resistance check
                     (>= (bo-eval-world-ready-bases world) 2)
                     (>= conf-eb-grad 2) ; physics: Terran holds >= 2 confirmed bases
                     (<= ew-killed-grad 2) ; pro-data: <= 2 SCV kills means bust did not break economy
                     (< ally-army-val (* BO-VC-PZ-WIPE-RATIO (max 250.0 bel-enemy-army-val))) ; physics: <1.60x army parity
                     (or (> (+ (ebldg-grad 'bunker) (ebldg-grad 'planetary-fortress)
                               (ebldg-grad 'factory) (eunit-grad 'siege-tank)
                               (eunit-grad 'siege-tank-sieged) (eunit-grad 'marauder))
                            0)
                         (>= sec (max 240.0 vc-grad-min-sec-bo))))] ; pro-data: max(4:00, hit-min+40s) held 2-base opponent lifts 26-Drone cap
               [(zvp-19d-speedling-roach-ravager)
                (and (>= (bo-eval-world-ready-bases world) 2)
                     (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))
                     (not (bo-scout-signals-enemy-cannon-rush? scouts))
                     (or (>= sec 320.0) ; pro-data: >= 5:20 (320.0s) post-spike window gives 225s push full walk + fight time
                         (and (>= sec 275.0) ; pro-data: >= 4:35 decisively held push (<0.85x enemy army) pivots early
                              (< ally-army-val (* 0.85 (max 250.0 bel-enemy-army-val)))) ; physics: <0.85x army parity floor
                         (and (>= sec 180.0) ; pro-data: >= 3:00 wiped enemy proxy production transitions immediately to macro
                              (<= conf-eb-grad 1)
                              (>= (if sum (opponent-world-summary-destroyed-min sum) 0) 200))))] ; physics: >= 200M enemy proxy destroyed
               [else #f])))))
  (define cheese-deflected?
    (or scouted-cheese-countered?
        (and (bo-cheese-meta? prelim-cm)
             (let* ([hit-min-sec prelim-hit-min-sec]
                    [sig-unit-ready-or-expired?
                     (or sig-unit-ready?
                         (>= sec (+ hit-min-sec 75.0)))] ; pro-data: +75.0s failsafe upper bound if signature unit never completes
                    [est-ew (exact->inexact
                             (max (owm-control-signals-estimated-workers sig)
                                  (if sum (opponent-world-summary-estimated-workers sum) 0)))]
                    [ally-w (exact->inexact (bo-eval-world-workers world))]
                    [ew-killed (exact->inexact ew-killed-grad)]
                    [destroyed-min-eq (/ (exact->inexact (if sum (opponent-world-summary-destroyed-min sum) 0)) 50.0)] ; physics: 50M per worker equivalent
                    [eff-damage-credit (max (* 2.5 ew-killed) destroyed-min-eq)] ; physics: 2.5x worker-kill or destroyed structure value credit
                    ;; W51-P1-4: Prevent vc Protoss/Zerg 5.2m cheese-commit lockout while preserving
                    ;; W48-OPEN-1 pre-signature-unit grace and leaving Terran TC 2.7-2.9m timing untouched.
                    [enemy-intel-or-trade-seen?
                     (or (> (hash-count kb-grad) 0)
                         (> (hash-count ku-grad) 0)
                         (>= conf-eb-grad 2) ; physics: >= 2 confirmed enemy bases
                         (> ew-killed 0.0)
                         (> destroyed-min-eq 0.0)
                         (and (frame-perception? fp)
                              (or (> (fp-enemy-visible-army-val fp) 0.0)
                                  (pair? (frame-perception-enemy-ths fp))
                                  (pair? (frame-perception-enemy-workers fp)))))]
                    [enemy-dying-1base?
                     (and (<= conf-eb-grad 1)
                          (< est-ew BO-VC-PZ-DYING-MAX-W)
                          (>= ally-army-val (* 1.40 (max 100.0 bel-enemy-army-val))))] ; governor-param: >=1.40x army advantage finishing dying 1-base enemy
                    [pz-decisive-wipe?
                     (or (>= ew-killed 6.0) ; pro-data: >= 6 confirmed enemy worker kills marks decisive econ wipe
                         (and (> destroyed-min-eq 0.0)
                              (>= ally-army-val (* BO-VC-PZ-WIPE-RATIO (max 150.0 bel-enemy-army-val)))))] ; pro-data: >= 1.60x army wipe after damage
                    [pz-vis-enemy-army-val
                     (if (frame-perception? fp)
                         (exact->inexact (fp-enemy-visible-army-val fp))
                         0.0)]
                    [pz-vis-enemy-army?
                     (> pz-vis-enemy-army-val 0.0)]
                    [anchor-enemy-dmg-val
                     (if (hash? anchors-bo)
                         (max (ht-int anchors-bo 'enemy-total-resources-lost 0)
                              (* 50 (ht-int anchors-bo 'enemy-workers-killed 0))) ; physics: 50M per killed enemy worker
                         0)]
                    [destroyed-enemy-val
                     (max anchor-enemy-dmg-val
                          (+ (if sum
                                 (+ (opponent-world-summary-destroyed-min sum)
                                    (opponent-world-summary-destroyed-gas sum))
                                 0)
                             (* 50 ew-killed-grad)))] ; physics: 50M per killed enemy worker plus destroyed enemy structures/units
                    [pz-enemy-static-def-cnt
                     (+ (ebldg-grad 'bunker)
                        (ebldg-grad 'photon-cannon)
                        (ebldg-grad 'shield-battery)
                        (ebldg-grad 'spine-crawler)
                        (ebldg-grad 'planetary-fortress))]
                    [pz-enemy-wall-bldg-cnt
                     (+ pz-enemy-static-def-cnt
                        (ebldg-grad 'gateway)
                        (ebldg-grad 'warp-gate)
                        (ebldg-grad 'cybernetics-core)
                        (ebldg-grad 'barracks)
                        (ebldg-grad 'supply-depot)
                        (ebldg-grad 'factory))]
                    [pz-known-enemy-army-val
                     (max pz-vis-enemy-army-val
                          (exact->inexact (if sum (opponent-world-summary-known-army-value sum) 0)))]
                    [pz-enemy-equal-or-larger-def?
                     (and (> pz-known-enemy-army-val 0.0)
                          (>= pz-known-enemy-army-val (max 150.0 ally-army-val)))] ; physics: confirmed defending army >= our standing army
                    [pz-enemy-walled-2base-or-defended?
                     (and (not enemy-dying-1base?)
                          (or (>= pz-enemy-static-def-cnt 2) ; pro-data: >= 2 static-defense structures (Bunker/Battery/Cannon/Spine/PF)
                              pz-enemy-equal-or-larger-def?
                              (and (>= conf-eb-grad 2) ; physics: >= 2 confirmed enemy bases walled/defended at Natural/ramp
                                   (or (>= pz-enemy-static-def-cnt 1) ; physics: >= 1 static-defense structure holding 2nd base
                                       (>= pz-enemy-wall-bldg-cnt 2) ; pro-data: >= 2 ramp/wall/prod structures defending 2nd base
                                       (> pz-known-enemy-army-val 0.0)))))]
                    [pz-def-equiv-val
                     (+ (max 150.0 bel-enemy-army-val pz-known-enemy-army-val)
                        (* 200.0 (exact->inexact pz-enemy-static-def-cnt)))] ; physics: static-defense structure adds ~200 resource-equiv defensive combat value
                    ;; W55-P1-4A: vc Protoss/Zerg >= 2:30 (3360f) zero-damage stabilized-opponent bailout.
                    ;; Preserves W48-OPEN-1 while a proxy is actively building its first un-scouted signature unit
                    ;; (`sig-unit-ready?` required) and preserves active cheeses dealing damage or killing a 1-base enemy.
                    [vc-pz-zero-dmg-bailout?
                     (and (memq race '(Protoss Zerg))
                          (not vc-commit-hold-bo?)
                          (>= frame BO-VC-PZ-ZERO-DMG-BAIL-FR) ; pro-data: >= 2:30 (3360f) zero-damage stabilized bailout horizon
                          sig-unit-ready?
                          (= destroyed-enemy-val 0)
                          (or pz-vis-enemy-army?
                              (and (>= pz-enemy-static-def-cnt 1)
                                   (>= sec vc-grad-min-sec-bo))) ; physics: fog-remembered static-def only bails past spec-hit-min-sec+40s
                          pz-enemy-walled-2base-or-defended?
                          (not pz-decisive-wipe?)
                          (< ally-army-val (* BO-VC-PZ-WIPE-RATIO pz-def-equiv-val)))]
                    [pz-fog-march-window?
                     (and sig-unit-ready?
                          (= ew-killed 0.0)
                          (not pz-vis-enemy-army?)
                          (or (< sec (+ hit-min-sec 70.0)) ; pro-data: preserve W44-P0-1 (c) fog-march arrival window through post-30s commit
                              (< frame 6048)))] ; pro-data: <4:30 (6048f) zero-contact fog-blind commit guard
                    [pz-contact-or-stabilized?
                     (or (> ew-killed 0.0)
                         (> destroyed-min-eq 0.0)
                         pz-vis-enemy-army?
                         (and (>= conf-eb-grad 2) ; physics: opponent established >= 2 bases
                              (not pz-fog-march-window?)))]
                    ;; W62-P0-1B (#5188729): Preserve 2-base Protoss timing (e.g. pvz-32p-8gate-chargelot-prism,
                    ;; hit-min-sec=285s) past 4:15 hard bailout while Twilight/Robo are actively building on >=2 bases
                    ;; and home is unbreached so WarpPrism + Chargelot wave actually warps in before 5:30 graduation.
                    [pz-two-base-timing-staging?
                     (and (eq? race 'Protoss)
                          (eq? (bo-playbook-archetype prelim-pb) 'two-base-timing)
                          (>= hit-min-sec 270.0) ; pro-data: >= 4:30 2-base timing spike window
                          (>= (bo-eval-world-total-bases world) 2)
                          (not rht-grad?)
                          (> (+ (count-equivalent-structures (bo-eval-world-total-buildings world) 'twilight-council)
                                (count-equivalent-structures (bo-eval-world-total-buildings world) 'robotics-facility))
                             0))]
                    [pz-hard-bail-sec
                     (max (+ hit-min-sec 40.0) ; pro-data: +40.0s post-hit-trigger graduation floor
                          (/ (exact->inexact
                              (if pz-two-base-timing-staging?
                                  (max BO-VC-PZ-BAILOUT-HARD-FR
                                       (inexact->exact (round (* (+ hit-min-sec 45.0) SC2-FASTER-FPS)))) ; pro-data: +45.0s post-hit staging grace
                                  BO-VC-PZ-BAILOUT-HARD-FR))
                             SC2-FASTER-FPS))]
                    [vc-pz-bailout?
                     ;; A queued unit can satisfy the production check before
                     ;; the wave leaves home. Keep the existing two-base grace.
                     (or (and vc-pz-zero-dmg-bailout?
                              (or cheese-committed-bo?
                                  (>= sec vc-grad-min-sec-bo)
                                  (and (not pz-two-base-timing-staging?)
                                       (attack-reached-base? fp anchors-bo))))
                         (and (memq race '(Protoss Zerg))
                              (not pz-fog-march-window?)
                              (not vc-commit-hold-bo?)
                              (or (and (>= sec (max 225.0 (+ hit-min-sec 40.0))) ; pro-data: max(3:45, hit-min+40s) post-signature contact graduation
                                       sig-unit-ready?
                                       pz-contact-or-stabilized?
                                       (not pz-decisive-wipe?)
                                       (< ally-army-val (* BO-VC-PZ-WIPE-RATIO (max 150.0 bel-enemy-army-val))))
                                  (and (>= sec pz-hard-bail-sec) ; pro-data: max(4:15, hit-min+40s) unconditional graduation unless opponent dying on 1 base
                                       (not enemy-dying-1base?)
                                       (or enemy-intel-or-trade-seen? (not sig-unit-ready?))))))]
                    ;; W54-P0-3B + W66-P0-2: Gate Terran graduation on max(2:45/3:15, hit-min+40s) and >=35s post-commit hold.
                    [t-fog-march-window?
                     (and (eq? race 'Terran)
                          sig-unit-ready?
                          (= ew-killed 0.0)
                          (= destroyed-min-eq 0.0)
                          (not pz-vis-enemy-army?)
                          (< conf-eb-grad 2) ; physics: enemy not yet confirmed on >= 2 bases
                          (< sec (+ hit-min-sec 40.0)) ; pro-data: preserve 40.0s Terran proxy arrival window
                          (< frame BO-VC-T-BAILOUT-HARD-FR))] ; pro-data: never hold fog-blind past 3:15 (4368f)
                    [vc-t-bailout?
                     (and (eq? race 'Terran)
                          (not t-fog-march-window?)
                          (not vc-commit-hold-bo?)
                          (or (and (>= sec (max 165.0 (+ hit-min-sec 40.0))) ; pro-data: max(2:45, hit-min+40s) Terran post-contact graduation
                                   sig-unit-ready?
                                   (or (> ew-killed 0.0)
                                       (> destroyed-min-eq 0.0)
                                       pz-vis-enemy-army?
                                       (>= conf-eb-grad 2)) ; physics: enemy stabilized >= 2 bases or held ramp
                                   (not pz-decisive-wipe?)
                                   (< ally-army-val (* BO-VC-PZ-WIPE-RATIO (max 150.0 bel-enemy-army-val))))
                              (and (>= sec (max 195.0 (+ hit-min-sec 40.0))) ; pro-data: max(3:15, hit-min+40s) Terran unconditional graduation unless enemy dying
                                   (not enemy-dying-1base?)
                                   (or enemy-intel-or-trade-seen? (not sig-unit-ready?)))))]
                    ;; W57-P0-3: >= 2:15 (3024f) pre-spawn proxy-stall & Main/Natural invasion bailout.
                    ;; Fires even when `(not sig-unit-ready?)` if (a) an early proxy's signature
                    ;; tech/production structure has not even started by 2:15, OR (b) >= 2 enemy combat
                    ;; units invade our Main/Natural perimeter before the proxy produces, while preserving
                    ;; W48-OPEN-1 whenever the proxy structure is actively building/alive and home is unbreached.
                    [proxy-bldgs (bo-cheese-meta-proxy-buildings prelim-cm)]
                    [early-proxy-cheese? (early-proxy? prelim-cm)]
                    [proxy-sig-bldgs
                     (filter (lambda (sym)
                               (not (memq sym '(pylon shield-battery supply-depot))))
                             proxy-bldgs)]
                    [proxy-sig-bldg (and (pair? proxy-sig-bldgs) (car proxy-sig-bldgs))]
                    [proxy-sig-req-cnt
                     (cond
                       [(not proxy-sig-bldg) 0]
                       [(memq proxy-sig-bldg '(barracks gateway))
                        (min 2 (for/sum ([s (in-list proxy-sig-bldgs)] #:when (eq? s proxy-sig-bldg)) 1))] ; physics: 2-Rax / multi-Gate proxy requires >= 2 started
                       [else 1])] ; physics: single-tech proxy (Stargate/Robo/Cannon/Spine) requires >= 1 started
                    [proxy-tech-unstarted?
                     (and early-proxy-cheese?
                          proxy-sig-bldg
                          (> proxy-sig-req-cnt 0)
                          (< (count-equivalent-structures (bo-eval-world-total-buildings world) proxy-sig-bldg)
                             proxy-sig-req-cnt))]
                    [home-ally-def-cnt (fp-inner-home-ally-combat-count fp anchors-bo)]
                    ;; W61-P0-1A (#5188423): Immediate bailout when enemy combat units (e.g. Zerglings)
                    ;; breach our home perimeter while proxy Terran has 0 home defenders (even if proxy Marines spawned).
                    [vc-undefended-home-breach-bailout?
                     (and early-proxy-cheese?
                          (eq? race 'Terran)
                          (not enemy-dying-1base?)
                          (>= home-invade-combat-cnt BO-VC-HOME-INVADE-MIN-CNT)
                          (= home-ally-def-cnt 0))] ; physics: 0 home defenders inside 34t while >= 2 enemies breach home
                    ;; W63-P0-1 (#5187476/#5187477/#5187702): When a vc proxy build already has a
                    ;; warping proxy Pylon/Barracks/Gateway (or completed proxy Barracks/Gateway, or
                    ;; completed proxy Pylon with an active proxy worker on-site) at the forward
                    ;; proxy site AND 0 home breach, extend pre-spawn stall grace by +560f (3024 -> 3584f = 2:40).
                    [proxy-foundation-active-safe?
                     (and early-proxy-cheese?
                          (< home-invade-combat-cnt BO-VC-HOME-INVADE-MIN-CNT) ; pro-data: <2 invading enemy combat units (lone scout does not void proxy grace)
                          (not rht-grad?)
                          (or (and (hash? anchors-bo)
                                   (eq? (hash-ref anchors-bo 'proxy-foundation-active? #f) #t))
                              (and (frame-perception? fp)
                                   (let* ([raw-pxy (and (hash? anchors-bo) (hash-ref anchors-bo 'proxy #f))]
                                          [main-xy (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f))]
                                          [nat-xy (and (hash? anchors-bo) (hash-ref anchors-bo 'natural #f))]
                                          [mx (if (and (pair? main-xy) (real? (car main-xy))) (exact->inexact (car main-xy)) 32.0)] ; physics: 32.0t default main X
                                          [my (if (and (pair? main-xy) (real? (cdr main-xy))) (exact->inexact (cdr main-xy)) 32.0)] ; physics: 32.0t default main Y
                                          [nx (if (and (pair? nat-xy) (real? (car nat-xy))) (exact->inexact (car nat-xy)) 52.0)] ; physics: 52.0t default nat X
                                          [ny (if (and (pair? nat-xy) (real? (cdr nat-xy))) (exact->inexact (cdr nat-xy)) 32.0)] ; physics: 32.0t default nat Y
                                          [px (and (pair? raw-pxy) (real? (car raw-pxy)) (exact->inexact (car raw-pxy)))]
                                          [py (and (pair? raw-pxy) (real? (cdr raw-pxy)) (exact->inexact (cdr raw-pxy)))]
                                          [ag (frame-perception-ally-all-grid fp)]
                                          [av (spatial-grid-entries ag)]
                                          [ac (spatial-grid-count ag)]
                                          [has-fwd-worker-near?
                                           (lambda (bx by)
                                             (for/or ([w (in-list (frame-perception-ally-workers fp))])
                                               (and (hash? w)
                                                    (real? (hash-ref w 'x #f))
                                                    (real? (hash-ref w 'y #f))
                                                    (<= (+ (sqr (- (exact->inexact (hash-ref w 'x 0.0)) bx))
                                                           (sqr (- (exact->inexact (hash-ref w 'y 0.0)) by)))
                                                        1024.0))))] ; physics: <= 32.0t^2 live worker on-site at proxy foundation
                                          [has-assigned-fwd-worker-and-prereq?
                                           (and (> (+ (count-equivalent-structures (bo-eval-world-total-buildings world) 'cybernetics-core)
                                                      (count-equivalent-structures (bo-eval-world-total-buildings world) 'barracks)
                                                      (count-equivalent-structures (bo-eval-world-total-buildings world) 'factory))
                                                   0) ; physics: active tech prerequisite finishing or ready
                                                (for/or ([w (in-list (frame-perception-ally-workers fp))])
                                                  (and (hash? w)
                                                       (real? (hash-ref w 'x #f))
                                                       (real? (hash-ref w 'y #f))
                                                       (let ([wx (exact->inexact (hash-ref w 'x mx))]
                                                             [wy (exact->inexact (hash-ref w 'y my))])
                                                         (and (> (+ (sqr (- wx mx)) (sqr (- wy my))) 784.0) ; physics: > 28.0t^2 outside Main
                                                              (> (+ (sqr (- wx nx)) (sqr (- wy ny))) 484.0))))))]) ; physics: > 22.0t^2 outside Natural
                                     (for/or ([i (in-range ac)])
                                       (define ae (vector-ref av i))
                                       (define asym (fp-entry-sym ae))
                                       (and (fp-entry-bldg? ae)
                                            (memq asym '(pylon barracks gateway))
                                            (let* ([bx (fp-entry-x ae)]
                                                   [by (fp-entry-y ae)]
                                                   [at-proxy?
                                                    (or (and px py
                                                             (<= (+ (sqr (- bx px)) (sqr (- by py))) 576.0)) ; physics: <= 24.0t^2 of proxy anchor
                                                        (and (> (+ (sqr (- bx mx)) (sqr (- by my))) 784.0) ; physics: > 28.0t^2 outside Main
                                                             (> (+ (sqr (- bx nx)) (sqr (- by ny))) 576.0)))] ; physics: > 24.0t^2 outside Natural
                                                   [uh (fp-entry-unit ae)]
                                                   [bp (and (hash? uh) (hash-ref uh 'build-progress (hash-ref uh 'build_progress 1.0)))]
                                                   [warping? (and (real? bp)
                                                                  (> (exact->inexact bp) 0.0) ; physics: > 0.0 placed foundation
                                                                  (< (exact->inexact bp) SC2-BUILD-COMPLETE-PROGRESS))])
                                              (and at-proxy?
                                                   (or warping?
                                                       (memq asym '(barracks gateway))
                                                       (has-fwd-worker-near? bx by)
                                                       has-assigned-fwd-worker-and-prereq?)))))))))]
                    [scaled-proxy-grace-fr
                     (max BO-VC-PRE-SPAWN-PROXY-GRACE-FR
                          (inexact->exact (round (* SC2-FASTER-FPS (- hit-min-sec 30.0)))))] ; pro-data: scale proxy foundation grace to max(3584f, hit-min-sec - 30.0s)
                    [eff-pre-spawn-stall-fr
                     (if proxy-foundation-active-safe?
                         scaled-proxy-grace-fr
                         BO-VC-PRE-SPAWN-STALL-FR)]
                    [vc-pre-spawn-proxy-stall-bailout?
                     (and early-proxy-cheese?
                          (not enemy-dying-1base?)
                          (not pz-decisive-wipe?)
                          (or (and (>= frame eff-pre-spawn-stall-fr) ; pro-data: >= 2:15 (or 2:40 with warping/active proxy foundation) pre-spawn stall bailout
                                   proxy-tech-unstarted?
                                   (or (not sig-unit) (not sig-unit-ready?)))
                              (and (>= frame BO-VC-PRE-SPAWN-STALL-FR) ; pro-data: >= 2:15 immediate home-invasion bailout
                                   (not sig-unit-ready?)
                                   (>= home-invade-combat-cnt BO-VC-HOME-INVADE-MIN-CNT))))]) ; physics: >= 2 invading combat units before proxy produces
               (or vc-undefended-home-breach-bailout?
                   vc-pre-spawn-proxy-stall-bailout?
                   vc-pz-bailout?
                   vc-t-bailout?
                   (and sig-unit-ready-or-expired?
                        (>= sec (+ hit-min-sec BO-CHEESE-DEFLECT-HOLD-SEC))
                        (>= (- (- est-ew ally-w) eff-damage-credit) BO-CHEESE-DEFLECT-NET-W)
                        (< ally-army-val (* 1.15 (max 1.0 bel-enemy-army-val))))))))) ; physics: < 1.15x army ratio cannot break defender

  (define init-pb
    (cond
      [cheese-rush-emergency-grad?
       (set-macro-engine-state-bo-branched-reason! st 'cheese-rush-defend)
       (set-macro-engine-state-bo-handoff-active?! st #f)
       (resolve-cheese-followup-pb prelim-pb race enemy-race)]
      [cheese-deflected?
       (set-macro-engine-state-bo-branched-reason! st 'cheese-deflected-followup)
       (set-macro-engine-state-bo-handoff-active?! st #f)
       (resolve-cheese-followup-pb prelim-pb race enemy-race)]
      [reactive-deescalate-to-macro?
       (set-macro-engine-state-bo-branched-reason! st #f)
       (set-macro-engine-state-bo-handoff-active?! st #f)
       std-macro-pb]
      [else prelim-pb]))

  ;; 2. Evaluate declarative frontier & reactive branch transitions
  (define zvx-spine-needed?
    (or rht-grad?
        (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
        (bo-scout-signals-enemy-cannon-rush? scouts)
        (and (bo-scout-signals-enemy-early-pool? scouts)
             (< conf-eb-grad 2)))) ; physics: 1-base early pool warrants defensive Spine
  (define world-for-front
    (cond
      ;; Only the active opening's branch check gets this exception.
      ;; Keep the original threat assessment for expansion and defense.
      [(and local-air-scout? (eq? init-pb prelim-pb))
       (struct-copy bo-eval-world world [natural-safe? #t])]
      [(and (bo-playbook? init-pb)
            (eq? (bo-playbook-id init-pb) 'ZvX-ANTI-EARLY-RUSH)
            (not zvx-spine-needed?)
            (= (count-equivalent-structures (bo-eval-world-total-buildings world) 'spine-crawler) 0))
       (struct-copy bo-eval-world world
                    [total-buildings (hash-set (bo-eval-world-total-buildings world) 'spine-crawler 1)])]
      [else world]))
  (define init-cm (and (bo-playbook? init-pb) (bo-playbook-cheese-meta init-pb)))
  (define init-early-proxy-cheese? (early-proxy? init-cm))
  ;; W63-P0-1 + W71-P0-1: Throughout the active proxy foundation / pre-hit window
  ;; (`max(3584f, hit-min-sec - 30.0s)` while tech proxy is starting, or `hit-min-sec + 20.0s`
  ;; once the proxy tech facility is started), a healthy active early proxy cheese with 0 home
  ;; threat/breach and 0 crossed enemy combat units must NOT self-abort on passive empty-main
  ;; or 1-base double-gas fog priors before its signature units spawn!
  (define init-hit-min-sec
    (if (and (bo-cheese-meta? init-cm) (hash? (bo-cheese-meta-hit-trigger init-cm)))
        (exact->inexact (hash-ref (bo-cheese-meta-hit-trigger init-cm) 'min-sec 150.0)) ; pro-data: 150.0s default hit timing
        150.0))
  (define init-proxy-sig-started?
    (and init-early-proxy-cheese?
         (for/or ([bs (in-list (bo-cheese-meta-proxy-buildings init-cm))]
                  #:when (not (memq bs '(pylon shield-battery supply-depot))))
           (> (count-equivalent-structures (bo-eval-world-total-buildings world) bs) 0))))
  (define init-proxy-passive-suppress-fr
    (if init-proxy-sig-started?
        (proxy-hit-grace-end init-hit-min-sec)
        (max BO-VC-PRE-SPAWN-PROXY-GRACE-FR
             (inexact->exact (round (* SC2-FASTER-FPS (- init-hit-min-sec 30.0))))))) ; pro-data: max(3584f, hit-min-sec - 30.0s) pre-placement tech prereq window
  (define active-proxy-suppress-early-passive-proxy?
    (and init-early-proxy-cheese?
         (< frame init-proxy-passive-suppress-fr)
         no-proxy-attack-contact?
         (not (known-proxy-building? owm))))
  ;; W63-P0-1 (#5190012): Before 1:40 (2240f), an active cheese playbook with 0 enemy Zerglings
  ;; seen and 0 home threat must NOT abort on passive early-pool latch alone (e.g. Pool + 2x Extractor
  ;; fast-tech Zerg after Random reveal).
  (define active-cheese-suppress-zero-ling-early-pool?
    (and (bo-cheese-meta? init-cm)
         (eq? enemy-race 'Zerg)
         (< frame 2240) ; pro-data: < 1:40 (2240f) pre-Zergling-confirmation early opening window
         (= e-ling-grad 0) ; physics: 0 confirmed/visible enemy Zerglings
         (not rht-grad?)
         (= home-invade-combat-cnt 0) ; physics: 0 invading enemy combat units at home
         (not (bo-scout-signals-enemy-worker-rush? scouts))
         (not (bo-scout-signals-enemy-cannon-rush? scouts))
         init-crossed-combat-low?))
  (define active-cheese-suppress-passive-1b-allin?
    (and (bo-playbook? init-pb)
         (bo-cheese-meta? init-cm)
         (not rht-grad?)
         (not (bo-scout-signals-enemy-worker-rush? scouts))
         (not (bo-scout-signals-enemy-cannon-rush? scouts))
         (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))
         (not (bo-scout-signals-enemy-early-pool? scouts))
         (< bel-eprod-grad 3) ; pro-data: < 3 enemy production facilities (rules out 3-Rax / 3-Gate all-in)
         (not (zerg-roach-ling-flood-detected? st owm sum sig fp enemy-race frame #:anchors anchors-bo))
         init-crossed-combat-low?))
  (define scouts-for-front
    (register-bo-scout-air-or-cloak-tech!
     (cond
       [reactive-deescalate-to-macro?
        (struct-copy bo-scout-signals scouts
                     [enemy-cannon-rush? #f]
                     [enemy-early-pool? #f]
                     [enemy-proxy-or-missing-prod? #f]
                     [enemy-1base-allin? #f]
                     [enemy-1base-double-gas? #f])]
       [(or active-proxy-suppress-early-passive-proxy?
            active-cheese-suppress-zero-ling-early-pool?
            active-cheese-suppress-passive-1b-allin?)
        (struct-copy bo-scout-signals scouts
                     [enemy-early-pool?
                      (and (not active-cheese-suppress-zero-ling-early-pool?)
                           (bo-scout-signals-enemy-early-pool? scouts))]
                     [enemy-proxy-or-missing-prod?
                      (and (not active-proxy-suppress-early-passive-proxy?)
                           (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))]
                     [enemy-1base-allin?
                      (and (not active-proxy-suppress-early-passive-proxy?)
                           (not active-cheese-suppress-passive-1b-allin?)
                           (bo-scout-signals-enemy-1base-allin? scouts))]
                     [enemy-1base-double-gas?
                      (and (not active-proxy-suppress-early-passive-proxy?)
                           (bo-scout-signals-enemy-1base-double-gas? scouts))])]
       [(and (eq? (macro-engine-state-bo-branched-reason st) 'cheese-deflected-followup)
             (not rht-grad?)
             (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))
             (not (bo-scout-signals-enemy-cannon-rush? scouts)))
        (struct-copy bo-scout-signals scouts [enemy-1base-allin? #f])]
       [else scouts])
     enemy-air-or-cloak-tech-grad?))
  (define raw-front0 (evaluate-bo-step-front init-pb world-for-front scouts-for-front))
  (define raw-front
    (if (and (memq (bo-front-result-branched-reason raw-front0) '(cheese-fallback-followup enemy-air-or-cloak-tech?))
             (memq enemy-race '(Zerg Terran Protoss))
             (bo-playbook? std-macro-pb)
             (not (eq? (bo-playbook-matchup (bo-front-result-active-playbook raw-front0))
                       (bo-playbook-matchup std-macro-pb))))
        (struct-copy bo-front-result
                     (evaluate-bo-step-front std-macro-pb world-for-front scouts-for-front)
                     [branched-reason (bo-front-result-branched-reason raw-front0)])
        raw-front0))
  (define next-pb (bo-front-result-active-playbook raw-front))
  (define prev-pb-id (and (bo-playbook? cur-active-pb) (bo-playbook-id cur-active-pb)))
  (define switched-pb?
    (or override-released-cheese?
        cheese-rush-emergency-grad?
        cheese-deflected?
        reactive-deescalate-to-macro?
        (not (eq? (bo-playbook-id next-pb) (bo-playbook-id init-pb)))
        (and prev-pb-id (not (eq? (bo-playbook-id next-pb) prev-pb-id)))))
  (when switched-pb?
    (set-macro-engine-state-bo-handoff-active?! st #f))
  (set-macro-engine-state-active-playbook! st next-pb)
  (when (bo-front-result-branched-reason raw-front)
    (set-macro-engine-state-bo-branched-reason! st (bo-front-result-branched-reason raw-front)))

  (define graduated-from-cheese-now?
    (and (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
         (or override-released-cheese?
             cheese-rush-emergency-grad?
             cheese-deflected?
             (and (bo-playbook? cur-active-pb)
                  (bo-cheese-meta? (bo-playbook-cheese-meta cur-active-pb)))
             (and (bo-playbook? prelim-pb)
                  (bo-cheese-meta? (bo-playbook-cheese-meta prelim-pb))))))
  (cond
    [graduated-from-cheese-now?
     (hash-set! BO-ST-CHEESE-GRADUATED-HT st #t)]
    [(and was-uninitialized? (< frame 224)) ; physics: < 10.0s fresh match init clears stale weak-table entry
     (hash-remove! BO-ST-CHEESE-GRADUATED-HT st)])
  (define eff-branch-reason
    (or (bo-front-result-branched-reason raw-front)
        (macro-engine-state-bo-branched-reason st)))
  (define cheese-followup-active?
    (and (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
         (or (not (not (memq eff-branch-reason
                             '(cheese-fallback-followup cheese-deflected-followup cheese-rush-defend enemy-air-or-cloak-tech?))))
             (hash-ref BO-ST-CHEESE-GRADUATED-HT st #f))))
  (define core-prereqs-ok?
    (core-opening-prereqs-satisfied? race world))

  ;; Latch handoff once reached on the active playbook (or cold midgame snapshot when core prereqs exist;
  ;; Law E.3: NEVER skip opening BO on cheese recovery while core prerequisites are missing!)
  (define cold-midgame-snapshot?
    (and was-uninitialized?
         (not (macro-step-input-override-playbook input))
         core-prereqs-ok?
         (>= frame 4480) ; pro-data: >= 3:20 cold-start midgame snapshot threshold
         (or (>= (bo-eval-world-ready-bases world) 2)
             (>= (bo-eval-world-supply-used world) 44)))) ; pro-data: >= 44 supply post-opening threshold
  (define cheese-recovery-handoff?
    (and cheese-followup-active?
         core-prereqs-ok?
         (or (eq? eff-branch-reason 'cheese-rush-defend)
             (memq eff-branch-reason '(enemy-air-or-cloak-tech?))
             enemy-air-or-cloak-tech-grad?
             (and (memq race '(Protoss Zerg))
                  (or (>= frame BO-VC-PZ-BAILOUT-TRADE-FR) ; pro-data: >= 3:45 vc Protoss/Zerg followup hands off immediately to unclamped macro
                      (and (eq? eff-branch-reason 'cheese-deflected-followup)
                           (>= frame BO-VC-PRE-SPAWN-STALL-FR)))) ; pro-data: >= 2:15 stalled/deflected vc P/Z cheese hands off immediately once core prereqs ready
             (and (eq? race 'Terran)
                  (or (>= frame BO-VC-T-BAILOUT-TRADE-FR) ; pro-data: >= 2:45 vc Terran followup hands off immediately to unclamped macro for Natural CC
                      (and (or (memq eff-branch-reason '(cheese-deflected-followup cheese-fallback-followup))
                               (and (hash-ref BO-ST-CHEESE-GRADUATED-HT st #f)
                                    (not (eq? eff-branch-reason 'cheese-rush-defend))))
                           (>= frame BO-VC-PRE-SPAWN-STALL-FR)))) ; pro-data: >= 2:15 graduated/stalled vc Terran hands off once Barracks+OC ready
             (and (>= frame 4032) ; pro-data: >= 3:00 (4032f) post-fallback 2-base recovery hands off to full macro scaling (#5185025)
                  (>= (bo-eval-world-total-bases world) 2))
             (>= frame BO-CHEESE-REC-HANDOFF-FR))))
  (define reactive-recovery-handoff?
    (and reactive-deescalate-to-macro?
         core-prereqs-ok?
         (>= frame BO-CHEESE-REC-HANDOFF-FR)))
  (define ku-bo (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define cal-u-bo (owm-calibrated-unit-counts owm))
  (define kb-bo (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define (bo-ecnt sym)
    (max (if (frame-perception? fp) (fp-enemy-count fp sym) 0)
         (ht-int ku-bo sym 0)
         (ht-int cal-u-bo sym 0)))
  (define (bo-ebcnt sym)
    (max (if (frame-perception? fp) (fp-enemy-count fp sym) 0)
         (ht-int kb-bo sym 0)))
  (define e-reaper-bo
    (max (bo-ecnt 'reaper)
         (owm-recent-unit-peak-count owm 'reaper)))
  (define e-marauder-bo (bo-ecnt 'marauder))
  (define e-rax-bo (owm-or-fp-enemy-count owm fp 'barracks))
  (define e-rax-tl-bo (owm-or-fp-enemy-count owm fp 'barracks-techlab))
  (define e-rax-rx-bo (bo-ebcnt 'barracks-reactor))
  (define enemy-confirmed-air-bo?
    (or (> (+ (bo-ecnt 'banshee) (bo-ecnt 'oracle) (bo-ecnt 'void-ray) (bo-ecnt 'phoenix)
              (bo-ecnt 'mutalisk) (bo-ecnt 'battlecruiser) (bo-ecnt 'liberator) (bo-ecnt 'liberator-ag))
           0)
        (> (+ (bo-ebcnt 'stargate) (bo-ebcnt 'spire) (bo-ebcnt 'starport-techlab) (bo-ebcnt 'fusion-core))
           0)))
  (define enemy-confirmed-cloak-bo?
    (or (and (frame-perception? fp)
             (pair? (frame-perception-enemy-cloaked-or-burrowed fp)))
        (> (+ (bo-ecnt 'banshee) (bo-ecnt 'dark-templar) (bo-ecnt 'ghost)
              (bo-ecnt 'widow-mine) (bo-ecnt 'widow-mine-burrowed)
              (bo-ecnt 'lurker) (bo-ecnt 'lurker-mp)
              (bo-ecnt 'lurker-burrowed) (bo-ecnt 'lurker-mp-burrowed))
           0)
        (> (+ (bo-ebcnt 'dark-shrine) (bo-ebcnt 'ghost-academy)
              (bo-ebcnt 'starport-techlab) (bo-ebcnt 'lurker-den) (bo-ebcnt 'lurker-den-mp))
           0)))
  (define protoss-reaper-rush-bo?
    (protoss-early-reaper-rush-active?
     race frame (bo-eval-world-live-units world)
     e-reaper-bo e-rax-bo e-rax-tl-bo e-rax-rx-bo e-marauder-bo
     #:early-gas? (owm-early-two-rax-gas? owm)))
  (define protoss-reaper-expand-blocked-bo?
    (protoss-reaper-rush-expand-blocked?
     race frame (bo-eval-world-live-units world)
     e-reaper-bo e-rax-bo e-rax-tl-bo e-rax-rx-bo e-marauder-bo
     #:early-gas? (owm-early-two-rax-gas? owm)))

  (define handoff-safety-valve?
    (and core-prereqs-ok?
         (not protoss-reaper-expand-blocked-bo?)
         (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
         (or (>= sec 360.0) ; pro-data: >= 6:00 (360.0s) hard upper bound on non-cheese opening BO lock
             (and (>= sec 210.0) ; pro-data: >= 3:30 post-tier-1 opening window
                  (>= (resource-ledger-avail-min ledger) 850))))) ; governor-param: >= 850M bank safety valve escapes stuck BO step
  (define eff-handoff?
    (and (not protoss-reaper-expand-blocked-bo?)
         (or (bo-front-result-handoff-active? raw-front)
             cold-midgame-snapshot?
             cheese-recovery-handoff?
             reactive-recovery-handoff?
             handoff-safety-valve?
             (and (not switched-pb?) (macro-engine-state-bo-handoff-active? st)))))
  (set-macro-engine-state-bo-handoff-active?! st eff-handoff?)

  ;; Acute home rush / multi-facility flood override if playbook lacks explicit reactive branch
  (define-values (home-val-34 home-val-18 _home-sup-34 real-home-threat?)
    (fp-inner-home-threat-values fp anchors-bo))
  ;; A global army count can unlock the natural while the ramp is overrun.
  ;; Decline this step for both the opening and the expansion governor.
  (when (and (= (bo-eval-world-ready-bases world) 1)
             (= (bo-eval-world-total-bases world) 1)
             (>= home-val-18 BO-HOME-THREAT-VAL-34)
             (for/or ([pt (in-list (resolve-inner-home-th-pts fp anchors-bo))])
               (outnumbered-at-hall? fp pt)))
    (ledger-add-step-refusal! ledger (race-expand-sym race)))
  (define under-home-pressure?
    (and (frame-perception? fp)
         real-home-threat?
         (>= home-val-34 BO-HOME-THREAT-VAL-34)
         (> home-val-34
            (max 150.0 (* BO-BREACH-CONTESTED-RATIO (fp-ally-army-val fp)))))) ; physics: real multi-unit home threat exceeds defender floor
  (define est-eb
    (max 1
         (owm-estimated-enemy-bases owm)
         (owm-control-signals-confirmed-bases sig)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)))
  (define bel-eprod
    (max (owm-control-signals-production-facility-count sig)
         (if sum (opponent-world-summary-production-facility-count sum) 0)))
  ;; A unit reaching the enemy base often reveals more production. During
  ;; the existing attack window, those buildings alone are not evidence
  ;; of a counterattack. Require a live lead unit and a powered proxy.
  (define proxy-holding-against-inferred-production?
    (and vc-commit-hold-bo?
         (early-proxy? prelim-cm)
         no-proxy-attack-contact?
         (frame-perception? fp)
         (< (fp-enemy-visible-army-val fp) BO-EARLY-ATTACK-MIN-VAL)
         sig-unit
         (positive? (fp-ally-count fp sig-unit))
         (forward-producer-started? fp anchors-bo prelim-cm sig-unit)
         (not (known-proxy-building? owm))))
  (define production-flood?
    (or (and (<= est-eb 1)
             (>= bel-eprod 3)) ; pro-data: >= 3 1-base production facilities after 115s = all-in
        (and (= est-eb 2)
             (or (and (<= frame 3920) (>= bel-eprod 3)) ; pro-data: <= 2:55 2-base 3+ Rax/Gate rush
                 (and (<= frame 5152) (>= bel-eprod 4)) ; pro-data: <= 3:50 2-base 4+ Rax/Gate flood
                 (and (>= bel-eprod 4)
                      (owm-control-signals-stopped-expanding? sig))))))
  (define enemy-flood-rush?
    (and (>= frame BO-ALLIN-DETECT-MIN-FRAME)
         (< (bo-eval-world-ready-bases world) 3)
         (or (zerg-roach-ling-flood-detected? st owm sum sig fp enemy-race frame)
             (and production-flood?
                  (not proxy-holding-against-inferred-production?)))
         (< ally-army-val (* 1.15 (max 150.0 bel-enemy-army-val))))) ; physics: outnumbered vs enemy flood
  (define rush-defend-cheese-hold?
    (and (eq? eff-branch-reason 'cheese-rush-defend)
         enemy-rush-emergency-hold?))
  (define protoss-early-proxy-or-3rax-rush?
    (and (eq? race 'Protoss)
         (< frame 4500) ; pro-data: <= 3:20 verified early proxy / 1-base 3-facility rush window
         (<= est-eb 1) ; physics: <= 1 confirmed enemy base
         ;; A forced defense also recalls the builder. Honor the same
         ;; grace window as the build front for an empty enemy main.
         (or (and (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
                  (not active-proxy-suppress-early-passive-proxy?))
             (>= bel-eprod 3)))) ; pro-data: >= 3 1-base enemy production facilities before 3:20 = all-in rush
  (define raw-front-forced-posture
    (let ([p (bo-front-result-forced-posture raw-front)])
      (if (and (eq? p 'defend-worker-rush) (not wr-early-gate-ok?))
          #f
          p)))
  (define-values (home-rax-cnt-bo proxy-rax-cnt-bo)
    (if (eq? race 'Terran)
        (fp-home-and-proxy-bldg-counts fp 'barracks anchors-bo)
        (values 0 0)))
  (define terran-proxy-undefended-breach?
    (and (eq? race 'Terran)
         (>= home-invade-combat-cnt BO-VC-HOME-INVADE-MIN-CNT)
         (or (> proxy-rax-cnt-bo 0) cheese-followup-active? (bo-cheese-meta? prelim-cm))
         (= (fp-inner-home-ally-combat-count fp anchors-bo) 0))) ; physics: 0 home defenders inside 34t of Main/Natural
  (define eff-forced-posture
    (or raw-front-forced-posture
        (cond
          [(and wr-early-gate-ok? (bo-scout-signals-enemy-worker-rush? scouts)) 'defend-worker-rush]
          [(or (bo-scout-signals-enemy-cannon-rush? scouts)
               (and (bo-scout-signals-enemy-early-pool? scouts) (< frame BO-EARLY-POOL-DEFENSE-END)) ; pro-data: <= 3:20 early pool defense
               protoss-early-proxy-or-3rax-rush?
               (and protoss-reaper-rush-bo? (not (bo-cheese-meta? prelim-cm))) ; pro-data: do not abort active proxy cheese solely from scouting enemy Barracks
               under-home-pressure?
               terran-proxy-undefended-breach?
               enemy-flood-rush?
               cheese-rush-emergency-grad?
               rush-defend-cheese-hold?)
           'defend-rush]
          [else #f])))

  (define scouted-eb-bo
    (max 1
         (owm-control-signals-confirmed-bases sig)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)
         (if (frame-perception? fp) (length (frame-perception-enemy-ths fp)) 0)))
  (define enemy-nat-pro-sec-bo
    (/ (exact->inexact (pro-natural-frame enemy-race race)) SC2-FASTER-FPS))
  (define enemy-nat-pad-verified-empty?
    (cond
      [(opponent-world-model? owm)
       (define pads (opponent-world-model-pads owm))
       (define nat-pro-fr (pro-natural-frame enemy-race race))
       (define pad
         (or (findf (lambda (p) (eq? (pad-belief-entry-label p) 'enemy-natural)) pads)
             (and (>= (length pads) 2) (second pads))))
       (and pad
            (eq? (pad-belief-entry-state pad) 'confirmed-empty)
            (>= (pad-belief-entry-last-cleared-frame pad) nat-pro-fr)
            (<= (- frame (pad-belief-entry-last-cleared-frame pad)) BO-PAD-CLEAR-FRESH-FRAMES))]
      [(opponent-world-summary? owm)
       (and (opponent-world-summary-stopped-expanding? owm)
            (not (opponent-world-summary-unscouted-expansion-ambiguity? owm)))]
      [else #f]))
  (define peaceful-unscouted-b3-ok?
    (and (not enemy-nat-pad-verified-empty?)
         (not under-home-pressure?)
         (not enemy-flood-rush?)
         (not (memq eff-forced-posture '(defend-rush defend-worker-rush)))
         (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))
         (not (bo-scout-signals-enemy-1base-allin? scouts))
         (not (bo-scout-signals-enemy-1base-double-gas? scouts))
         (not (and (<= est-eb 1) (>= bel-eprod 3))))) ; pro-data: >= 3 1-base enemy production facilities is NOT peaceful unscouted
  (define b3-hold-max-sec
    (cond
      [(and (eq? race 'Protoss)
            (not (eq? enemy-race 'Protoss))
            peaceful-unscouted-b3-ok?)
       260.0] ; pro-data: >= 260.0s (4:20) releases Protoss PvZ/PvT 3rd Nexus when enemy Natural is unscouted
      [(and (eq? race 'Terran)
            peaceful-unscouted-b3-ok?)
       270.0] ; pro-data: >= 270.0s (4:30) releases Terran 3rd CC when enemy Natural is unscouted
      [else
       390.0])) ; pro-data: >= 390.0s (6:30) safety timer unlocks 3rd base vs verified 1-base / proxy / rush / unscouted PvP (#5178582)
  (define unscouted-pvp-b3-hold?
    (and (not (eq? race 'Zerg)) ; pro-data: P/T hold 3rd Nexus/CC vs 1-base opponent; Zerg 3rd Hatch gated in WE governor
         (<= scouted-eb-bo 1) ; physics: <= 1 scouted enemy base
         (or (and (eq? race 'Protoss) (eq? enemy-race 'Protoss))
             (and (>= sec (+ enemy-nat-pro-sec-bo 30.0)) ; pro-data: >= 30s past enemy pro Natural timing without 2nd base
                  (or (<= est-eb 1)
                      (bo-scout-signals-enemy-1base-allin? scouts)
                      (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
                      (bo-scout-signals-enemy-1base-double-gas? scouts))))
         (< standing-combat-sup 28.0) ; pro-data: >= 28 army supply before 3rd Nexus/CC vs 1-base opponent
         (< sec b3-hold-max-sec)))
  (define BO-HANDOFF-SYNTH-BACKBONE-SYMS
    '(engineering-bay factory starport
      roach-warren baneling-nest evolution-chamber lair
      robotics-facility forge twilight-council))
  (define cross-reactive-deescalated-ho?
    (and (bo-playbook? next-pb)
         (memq (bo-playbook-id next-pb) '(TvX-ANTI-PROXY-BUNKER-TANK ZvX-ANTI-EARLY-RUSH))
         (bo-playbook? std-macro-pb)
         (not (memq eff-forced-posture '(defend-rush defend-worker-rush)))
         (not under-home-pressure?)))
  (define ho-source-pb
    (if cross-reactive-deescalated-ho? std-macro-pb next-pb))
  (when (and cross-reactive-deescalated-ho? eff-handoff?)
    (set-macro-engine-state-active-playbook! st std-macro-pb)
    (unless cheese-followup-active?
      (set-macro-engine-state-bo-branched-reason! st #f)))
  (define synth-backbone-chain
    (if (and eff-handoff?
             (or cheese-followup-active? reactive-recovery-handoff?)
             (bo-playbook? ho-source-pb))
        (let* ([tot-w (bo-eval-world-total-buildings world)]
               [src-steps (if (pair? (bo-playbook-steps ho-source-pb))
                              (bo-playbook-steps ho-source-pb)
                              (if (and cheese-followup-active? (bo-playbook? std-macro-pb))
                                  (bo-playbook-steps std-macro-pb)
                                  '()))])
          (remove-duplicates
           (for/list ([s (in-list src-steps)]
                      #:when (let ([ts (bo-step-target-sym s)])
                               (and (memq ts BO-HANDOFF-SYNTH-BACKBONE-SYMS)
                                    (= (count-equivalent-structures tot-w ts) 0))))
             (bo-step-target-sym s))))
        '()))
  (define base-handoff-spec
    (let ([raw-ho (if (and cross-reactive-deescalated-ho? (bo-playbook-handoff std-macro-pb))
                      (bo-playbook-handoff std-macro-pb)
                      (bo-front-result-handoff raw-front))])
      (if (and (bo-handoff-spec? raw-ho) (pair? synth-backbone-chain))
          (struct-copy bo-handoff-spec raw-ho
                       [tech-chain (remove-duplicates
                                    (append synth-backbone-chain
                                            (bo-handoff-spec-tech-chain raw-ho)))])
          raw-ho)))
  (define active-unbreached-terran-cheese-bo?
    (and (eq? race 'Terran)
         (bo-playbook? next-pb)
         (bo-cheese-meta? (bo-playbook-cheese-meta next-pb))
         (not eff-handoff?)
         (not cheese-followup-active?)
         (= home-invade-combat-cnt 0)
         (not under-home-pressure?)
         (not (memq eff-forced-posture '(defend-rush defend-worker-rush)))))
  (define reaper-response (terran-reaper-response input))
  (define confirmed-terran-reaper-rush-bo?
    (and (not active-unbreached-terran-cheese-bo?)
         (reaper-emergency? reaper-response)))
  (define hold-premature-tvp-ghost-academy?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Protoss)
         (or (< (bo-eval-world-total-bases world) 3) ; pro-data: >= 3 bases before unprompted TvP GhostAcademy
             (< (count-equivalent-structures (bo-eval-world-total-buildings world) 'barracks) 5)) ; pro-data: >= 5 Barracks Bio backbone first
         (= (+ (ebldg-grad 'templar-archive) (ebldg-grad 'dark-shrine)
               (eunit-grad 'high-templar) (eunit-grad 'archon) (eunit-grad 'dark-templar))
            0))) ; physics: 0 observed enemy Templar / Archon / DarkTemplar tech
  (define gated-handoff-spec
    (let ([ho0 (if (and hold-premature-tvp-ghost-academy?
                        (bo-handoff-spec? base-handoff-spec)
                        (memq 'ghost-academy (bo-handoff-spec-tech-chain base-handoff-spec)))
                   (struct-copy bo-handoff-spec base-handoff-spec
                                [tech-chain (filter (lambda (s) (not (eq? s 'ghost-academy)))
                                                    (bo-handoff-spec-tech-chain base-handoff-spec))])
                   base-handoff-spec)])
      (cond
        [(and confirmed-terran-reaper-rush-bo? (bo-handoff-spec? ho0))
         (struct-copy bo-handoff-spec ho0
                      [tech-chain (filter (lambda (s)
                                            (not (memq s '(starport starport-techlab starport-reactor
                                                           viking-fighter viking medivac banshee liberator
                                                           raven factory-techlab))))
                                          (bo-handoff-spec-tech-chain ho0))])]
        [(and protoss-reaper-rush-bo? (bo-handoff-spec? ho0))
         (struct-copy bo-handoff-spec ho0
                      [tech-chain (filter (lambda (s)
                                            (not (protoss-reaper-rush-suppressed-sym?
                                                  s
                                                  #:enemy-confirmed-air? enemy-confirmed-air-bo?
                                                  #:enemy-confirmed-cloak? enemy-confirmed-cloak-bo?)))
                                          (bo-handoff-spec-tech-chain ho0))]
                      [upgrade-chain (filter (lambda (s)
                                               (not (protoss-reaper-rush-suppressed-sym?
                                                     s
                                                     #:enemy-confirmed-air? enemy-confirmed-air-bo?
                                                     #:enemy-confirmed-cloak? enemy-confirmed-cloak-bo?)))
                                             (bo-handoff-spec-upgrade-chain ho0))])]
        [else ho0])))
  (define eff-handoff-spec
    (let* ([raw-ho gated-handoff-spec]
           [ho1
            (if (not unscouted-pvp-b3-hold?)
                raw-ho
                (let ([cap-b (max 2 (bo-eval-world-total-bases world))])
                  (if (bo-handoff-spec? raw-ho)
                      (let* ([orig-wc (bo-handoff-spec-worker-cap raw-ho)]
                             [orig-rs (bo-handoff-spec-worker-cap-release-sec raw-ho)]
                             [orig-mb (bo-handoff-spec-max-bases raw-ho)]
                             [eff-wc (if (and orig-wc (> orig-rs 0.0) (>= sec orig-rs)) #f orig-wc)])
                        (bo-handoff-spec (bo-handoff-spec-at-sexp raw-ho)
                                         (bo-handoff-spec-base-comp raw-ho)
                                         (bo-handoff-spec-tech-chain raw-ho)
                                         (bo-handoff-spec-upgrade-chain raw-ho)
                                         eff-wc
                                         (max orig-rs b3-hold-max-sec)
                                         (if orig-mb (min orig-mb cap-b) cap-b)))
                      (bo-handoff-spec #t (hasheq) synth-backbone-chain '() #f b3-hold-max-sec cap-b))))])
      (if (not protoss-reaper-rush-bo?)
          ho1
          (let ([cap-pr (max 1 (bo-eval-world-total-bases world))]
                [rel-pr 360.0]) ; pro-data: <= 6:00 (360.0s) anti-Reaper expand cap release ceiling
            (if (bo-handoff-spec? ho1)
                (let ([orig-mb (bo-handoff-spec-max-bases ho1)]
                      [orig-rs (bo-handoff-spec-worker-cap-release-sec ho1)])
                  (struct-copy bo-handoff-spec ho1
                               [worker-cap-release-sec (max orig-rs rel-pr)]
                               [max-bases (if orig-mb (min orig-mb cap-pr) cap-pr)]))
                (bo-handoff-spec #t (hasheq) '() '() #f rel-pr cap-pr))))))

  (define front-branch-reason
    (let ([raw-br (or (bo-front-result-branched-reason raw-front)
                      (macro-engine-state-bo-branched-reason st))])
      (if (and cheese-followup-active?
               (not (memq raw-br '(cheese-fallback-followup cheese-deflected-followup cheese-rush-defend))))
          'cheese-fallback-followup
          raw-br)))
  (define early-pool-defense?
    (and (eq? race 'Protoss) (eq? enemy-race 'Zerg)
         (eq? eff-forced-posture 'defend-rush)
         (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
         (<= frame BO-EARLY-POOL-2BASE-MAX-FR)
         (= (bo-eval-world-total-bases world) 1)))
  (define defending-early-lings?
    (and early-pool-defense?
         (>= e-ling-grad 4))) ; pro-data: early Pool threshold used by the scout signals
  ;; The anti-proxy build calls for two Gateways before the natural. An
  ;; empty main alone also occurs against idle opponents. Require evidence
  ;; of SCV production, no observed gas, and a current missing-production
  ;; warning. A normal Barracks or expansion scout releases the hold.
  (define missing-rax-defense?
    (and (eq? race 'Protoss) (eq? enemy-race 'Terran)
         (bo-playbook? next-pb)
         (eq? (bo-playbook-id next-pb) 'PvT-ANTI-1BASE-PROXY)
         (= (bo-eval-world-total-bases world) 1)
         (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
         (owm-scouted-enemy-main? owm)
         (zero? (owm-control-signals-home-prod-count sig))
         (zero? (owm-control-signals-confirmed-geysers sig))
         (>= (owm-control-signals-inferred-proxy-rush-floor sig) BO-PROXY-FLOOR-THRESH)
         sum (> (ht-int (opponent-world-summary-known-unit-counts sum) 'scv)
                SC2-STARTING-WORKERS)))
  (define defense-gateway
    (and missing-rax-defense?
         (findf (lambda (s) (and (eq? (bo-step-target-sym s) 'gateway)
                                 (> (bo-step-target-count s) 1)))
                (bo-playbook-steps next-pb))))
  (define needs-defense-gateway?
    (and defense-gateway (not eff-handoff?)
         (not (bo-step-satisfied? defense-gateway world))
         (bo-step-trigger-ready? defense-gateway world)
         (bo-step-prereqs-ready? defense-gateway world)))
  ;; Between Zergling waves the main can look safe while the natural is
  ;; exposed. Both the recovery build and the expansion governor can request
  ;; a Nexus. Decline both orders and savings on this step only.
  (define hold-exposed-natural?
    (and (eq? race 'Protoss) (eq? enemy-race 'Zerg)
         (= (bo-eval-world-ready-bases world) 1)
         (= (bo-eval-world-total-bases world) 1)
         (owm-control-signals-early-pool-latched? sig)
         (positive? (owm-control-signals-inferred-proxy-rush-floor sig))
         (positive? e-ling-grad)
         (frame-perception? fp)
         (< (fp-inner-home-ally-combat-count fp anchors-bo) 2))) ; governor-param: one guard for the wall and one for the builder
  (when (or hold-exposed-natural? needs-defense-gateway?)
    (ledger-add-step-refusal! ledger 'nexus))
  ;; Classic vs Elazer and NightMare vs Scarlett started a second Gateway
  ;; and fielded two Zealots before the first Adept. Spend the open slot
  ;; before a Probe can take the supply. Leave the second Gate for the Core.
  (when (and defending-early-lings?
             (frame-perception? fp)
             (positive? (fp-enemy-count fp 'zergling))
             (positive? (crossed-enemy-unit-count owm fp 'zergling))
             (= (count-equivalent-structures (bo-eval-world-ready-buildings world) 'gateway) 1)
             (let ([total (bo-eval-world-total-buildings world)])
               (and (> (count-equivalent-structures total 'gateway) 1)
                    (> (count-equivalent-structures total 'pylon) 1)
                    (positive? (count-equivalent-structures total 'cybernetics-core))))
             (zero? (count-equivalent-structures (bo-eval-world-ready-buildings world) 'cybernetics-core)))
    (define node (lookup-sc2-tech-node 'zealot))
    (define guards (count-equivalent-units (bo-eval-world-live-units world) 'zealot))
    (define cost (sc2-tech-node-supply-cost node))
    (define free-in (hash-ref (or (macro-step-input-slot-next-free-sec input) (hasheq)) 'gateway +inf.0))
    (define power-in (hash-ref (or (macro-step-input-in-progress-etas-sec input) (hasheq)) 'pylon 0.0))
    ;; A Probe can take the last supply just before the first guard exits.
    ;; Recheck every step and release as soon as power will come first.
    (when (and (<= guards 1) (= (resource-ledger-avail-supply ledger) cost)
               (< free-in power-in))
      (ledger-add-step-refusal! ledger 'probe))
    (when (and (= guards 1) (positive? (ledger-open-slot-count ledger 'gateway)))
      (ledger-try-commit!
       ledger
       (ledger-request 'zealot 'bo 'T0-survival (tech-node-action-kind node)
                       (sc2-tech-node-min-cost node) (sc2-tech-node-gas-cost node) cost
                       'gateway (tech-node-slot-duration-sec node) 1 #f 'early-pool-reinforcement))))
  ;; In 14 pro PvT openings against gas and forward Barracks, 13 started
  ;; the natural before Core completion. All fielded a Stalker or Adept
  ;; before a second Zealot. Reserve one slot after expanding.
  (when (and (eq? race 'Protoss) (eq? enemy-race 'Terran)
             (not eff-handoff?) (bo-playbook? next-pb)
             (> (bo-eval-world-total-bases world) 1)
             (eq? (bo-playbook-id next-pb) 'PvT-ANTI-1BASE-PROXY)
             (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
             (positive? (owm-control-signals-confirmed-geysers sig))
             (positive? (count-equivalent-units (bo-eval-world-live-units world) 'zealot))
             (zero? (protoss-reaper-rush-ranged-count (bo-eval-world-live-units world)))
             (zero? (count-equivalent-structures (bo-eval-world-ready-buildings world) 'cybernetics-core))
             (positive? (count-equivalent-structures (bo-eval-world-total-buildings world) 'cybernetics-core))
             (positive? (ledger-open-slot-count ledger 'gateway)))
    (define eta (hash-ref (or (macro-step-input-in-progress-etas-sec input) (hasheq))
                          'cybernetics-core #f))
    (define defender (lookup-sc2-tech-node 'stalker))
    (define cost (sc2-tech-node-min-cost defender))
    (define gas (sc2-tech-node-gas-cost defender))
    ;; Save only when a Zealot would occupy the slot past Core completion
    ;; and there is less than one Stalker's mineral income left to collect.
    (when (and (real? eta) (<= 0.0 eta)
               (< eta (tech-node-slot-duration-sec (lookup-sc2-tech-node 'zealot)))
               (<= (* eta (resource-ledger-m-rate-sec ledger)) cost)
               (>= (resource-ledger-avail-gas ledger) gas))
      (ledger-reserve!
       ledger (ledger-request 'stalker 'bo 'T0-survival (tech-node-action-kind defender)
                              cost gas (sc2-tech-node-supply-cost defender) 'gateway
                              (tech-node-slot-duration-sec defender) 1 #f 'opening-ranged-defense))))
  ;; A fallback can reopen the natural while proxy units are still crossing.
  ;; Five of six 2024 pro TvT defenses against forward Barracks started the
  ;; Factory first. All faced Reapers, so infer no specific unit from gas.
  (define protect-fallback-factory?
    (and cheese-followup-active?
         (eq? race 'Terran) (eq? enemy-race 'Terran)
         (< frame BO-VC-T-BAILOUT-TRADE-FR)
         (= (bo-eval-world-total-bases world) 1)
         (= (bo-eval-world-ready-bases world) 1)
         (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
         (owm-scouted-enemy-main? owm)
         (zero? (owm-control-signals-home-prod-count sig))
         (positive? (owm-control-signals-confirmed-geysers sig))
         (zero? (count-equivalent-structures (bo-eval-world-ready-buildings world) 'factory))))
  (when protect-fallback-factory?
    (ledger-add-step-refusal! ledger 'command-center))
  (define pending-steps (bo-front-result-frontier-steps raw-front))
  (define eff-frontier-steps
    (cond
      [eff-handoff? '()]
      [protoss-reaper-rush-bo?
       (filter (lambda (s)
                 (and (not (eq? (bo-step-kind s) 'expand))
                      (not (protoss-reaper-rush-suppressed-sym?
                            (bo-step-target-sym s)
                            #:enemy-confirmed-air? enemy-confirmed-air-bo?
                            #:enemy-confirmed-cloak? enemy-confirmed-cloak-bo?))))
               (bo-front-result-frontier-steps raw-front))]
      ;; While the Core is building, a Probe can start the next Gateway.
      ;; Once the Core finishes, prioritize the first Stalker.
      [(and needs-defense-gateway?
            (not (memq defense-gateway pending-steps))
            (positive? (count-equivalent-structures (bo-eval-world-total-buildings world)
                                                   'cybernetics-core))
            (zero? (count-equivalent-structures (bo-eval-world-ready-buildings world)
                                               'cybernetics-core)))
       (cons defense-gateway pending-steps)]
      ;; Both observed sub-20s Pool defenses had a first Zealot by 1:46.
      ;; With both steps due, fund the guard before the Core. The ledger
      ;; can still issue both orders together when the bank covers them.
      [(and defending-early-lings?
            (pair? pending-steps) (pair? (cdr pending-steps))
            (eq? (bo-step-target-sym (car pending-steps)) 'cybernetics-core)
            (eq? (bo-step-target-sym (cadr pending-steps)) 'zealot)
            (positive? (ht-int (resource-ledger-open-slots ledger) 'gateway 0)))
       (list* (cadr pending-steps) (car pending-steps) (cddr pending-steps))]
      [else pending-steps]))
  (define front
    (bo-front-result
     (if (and cross-reactive-deescalated-ho? eff-handoff?) std-macro-pb next-pb)
     front-branch-reason
     eff-handoff?
     eff-forced-posture
     eff-frontier-steps
     (if eff-handoff? 0 (bo-front-result-active-gas-pull-count raw-front))
     (bo-front-result-energy-hints raw-front)
     eff-handoff-spec))

  (define directives-ht (make-hasheq))
  (define hold-home-power?
    (and defending-early-lings?
         (positive? (count-equivalent-structures (bo-eval-world-total-buildings world) 'pylon))
         (main-without-natural? fp anchors-bo '(gateway warp-gate)
                                '(nexus gateway warp-gate forge pylon cybernetics-core))))
  ;; Generic recovery would reserve the same Gateway again as a Core
  ;; prerequisite. Let the defense choose the powered side of the wall.
  (define defense-owns-gateway?
    (and early-pool-defense? cheese-followup-active?
         (zero? (count-equivalent-structures (bo-eval-world-total-buildings world) 'gateway))
         (for/or ([step (in-list eff-frontier-steps)])
           (and (eq? (bo-step-target-sym step) 'gateway)
                (bo-step-trigger-ready? step world)
                (bo-step-prereqs-ready? step world)))))
  (define main-gateway?
    (and defense-owns-gateway?
         (main-without-natural? fp anchors-bo '(pylon) '(pylon) #:ready? #t)))
  ;; The supply governor can fund the Pylon before the build order does.
  (when (and hold-home-power? (positive? (ledger-committed-unit-count ledger 'pylon)))
    (hash-set! directives-ht 'pylon (bo-directives #f 0 #f 'main #f #t)))
  (define swap-orders-rev '())
  (define repaired-rev '())

  ;; Terran & Protoss 3-Rax Mass Reaper hard-counter invariants (active both pre- and post-handoff):
  ;; 1. Terran (`#5188643`/`#5188630`): Defer `starport` (and Viking/Medivac detour) and non-Cyclone
  ;;    `factory-techlab` until >= 6 Marines + >= 4 Hellions (or >= 1 Cyclone) stand; accelerate
  ;;    2nd Barracks (<= 3:15) + `factory-reactor`, suppress friendly Reapers, and schedule 1 Main
  ;;    mineral-line / cliff-edge Bunker when >= 3 enemy Reapers breach the Main!
  ;; 2. Protoss (`#5188737`): Schedule 1 Main mineral-line `shield-battery` under >= 3 early Reapers
  ;;    before 5:00 and prioritize Stalkers/Adepts over greedy Nexus or Stargate until stabilized.
  (define live-marines-bo (count-equivalent-units (bo-eval-world-live-units world) 'marine))
  (define live-hellions-bo
    (+ (count-equivalent-units (bo-eval-world-live-units world) 'hellion)
       (count-equivalent-units (bo-eval-world-live-units world) 'hellbat)))
  (define defer-ftl-for-hellions? reaper-response)
  (define defer-robo-vs-mass-reapers?
    (and (eq? race 'Protoss)
         (<= frame 10800) ; pro-data: <= 8:02 (10800f) anti-mass-Reaper Stalker/Battery stabilization window
         (or (>= e-reaper-bo 2) ; pro-data: >= 2 cliff-jumping Light Reapers require Stalkers/Adepts before slow Immortals
             (and (>= e-rax-bo 3) (= e-marauder-bo 0))) ; pro-data: >= 3 naked Barracks (3-Rax Reaper) holds Robo for Stalkers
         (= (+ e-marauder-bo (bo-ecnt 'siege-tank) (bo-ecnt 'siege-tank-sieged) (bo-ecnt 'cyclone)) 0))) ; physics: 0 armored Marauder/Mech threats
  (when (and defer-robo-vs-mass-reapers?
             (not protoss-reaper-rush-bo?) ; physics: keep Protoss anti-Reaper hold active until >= 6 Stalkers/Adepts under >= 3 early Reapers
             core-prereqs-ok?
             (>= (protoss-reaper-rush-ranged-count (bo-eval-world-live-units world))
                 PROTOSS-REAPER-EXPAND-MIN-RANGED)) ; pro-data: >= 4 live Stalkers/Adepts graduates reactive anti-Reaper opening to macro expand handoff
    (set-macro-engine-state-bo-handoff-active?! st #t))
  ;; W67-P0-1: Under active Protoss 3-Rax Mass Reaper rush (`protoss-reaper-rush-bo?`),
  ;; suppress Observer/Robo/Twilight slot usage and prune speculative Stage-1 Pylon bloat
  ;; when >= 4 free supply or an in-progress Pylon already exists so Gateway #2/#3 & Stalkers fire first.
  (when protoss-reaper-rush-bo?
    (when (and (not enemy-confirmed-cloak-bo?)
               (= (+ e-marauder-bo (bo-ecnt 'siege-tank) (bo-ecnt 'siege-tank-sieged) (bo-ecnt 'cyclone)) 0))
      (hash-set! (resource-ledger-open-slots ledger) 'robotics-facility 0))
    (hash-set! (resource-ledger-open-slots ledger) 'twilight-council 0)
    (define sup-free-pr
      (- (macro-step-input-supply-cap input) (macro-step-input-supply-used input)))
    (define in-prog-pylons-pr
      (max 0 (- (count-equivalent-structures (bo-eval-world-total-buildings world) 'pylon)
                (count-equivalent-structures (bo-eval-world-ready-buildings world) 'pylon))))
    (when (or (>= sup-free-pr 4) ; physics: >= 4 free supply covers 2 Stalkers without speculative Pylon
              (> in-prog-pylons-pr 0)) ; physics: in-progress Pylon already incoming
      (define (speculative-pylon-req? rq)
        (and (eq? (ledger-request-id rq) 'pylon)
             (not (eq? (ledger-request-reason rq) 'supply-unblock))))
      (ledger-prune! ledger speculative-pylon-req?)))
  ;; A Forge opener can finish a Cannon before a new Gateway produces its
  ;; first Zealot. Only use the Forge after switching to home defense.
  (define ready-home-gates
    (count-equivalent-structures (bo-eval-world-ready-buildings world) 'gateway))
  ;; The scout can see a finished Pool before the first Zerglings hatch.
  ;; Once the attack has ended, reserve the home Cannon before gas and
  ;; production. A second base or double gas still needs unit evidence.
  (define first-cannon?
    (and (zero? ready-home-gates)
         (or defending-early-lings?
             (and early-pool-defense? cheese-followup-active?
                  (owm-control-signals-early-pool-latched? sig)
                  (= conf-eb-grad 1)
                  (< (owm-control-signals-confirmed-geysers sig) 2))))) ; physics: both main geysers
  (define check-followup?
    (and (eq? race 'Protoss) (eq? enemy-race 'Zerg)
         (positive? ready-home-gates)
         (= (bo-eval-world-total-bases world) 1)
         (or (owm-control-signals-early-pool-latched? sig)
             (eq? (bo-playbook-id next-pb) 'PvZ-ANTI-EARLY-POOL))
         (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
         (frame-perception? fp)
         (positive? (fp-ally-total-count fp 'photon-cannon))
         (positive? (fp-enemy-count fp 'zergling))))
  (when (and (or first-cannon? check-followup?)
             (positive? (count-equivalent-structures (bo-eval-world-ready-buildings world) 'forge))
             (frame-perception? fp))
    (define home (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f)))
    (define (near-main? pred)
      (and (pair? home) (real? (car home)) (real? (cdr home))
           (fp-grid-ormap-within
            (frame-perception-ally-all-grid fp)
            (exact->inexact (car home)) (exact->inexact (cdr home))
            16.0 pred #:include-bldgs? #t))) ; physics: Main perimeter used for mineral-line defense
    (define (ready-pylon? e _d2)
      (and (eq? (fp-entry-sym e) 'pylon) (ready-building? e)))
    ;; After the first guard arrives, reinforce a lone home Cannon only
    ;; when another wave at the main exceeds the local mobile ground supply.
    ;; A remembered Pool alone cannot tell us if the main is under attack.
    (define (overrun?)
      (define x (exact->inexact (car home)))
      (define y (exact->inexact (cdr home)))
      (define radius (sqrt BO-HOME-PERIM-18-SQ))
      (define nearby (fp-grid-query-radius (frame-perception-ally-all-grid fp) x y radius))
      (define cannons (filter (lambda (e) (eq? (fp-entry-sym e) 'photon-cannon)) nearby))
      (and (= (length cannons) 1)
           (ready-building? (car cannons))
           (let ([guards
                  (for/sum ([e (in-list nearby)]
                            #:when (and (fp-entry-combat? e) (fp-entry-ready-ally? e)
                                        (not (fp-entry-air? e))))
                    (fp-entry-sup e))]
                 [ling-supply
                  (for/sum ([e (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                              x y radius #:include-bldgs? #f))]
                            #:when (eq? (fp-entry-sym e) 'zergling))
                    (fp-entry-sup e))])
             (< 0 guards ling-supply))))
    ;; A visible forward Cannon cannot cover home. An order still on its
    ;; way to the site has no position in the grid yet, so wait for it.
    (when (and (near-main? ready-pylon?)
               (if first-cannon?
                   (not (near-main? (lambda (e _d2) (eq? (fp-entry-sym e) 'photon-cannon))))
                   (overrun?))
               (<= (count-equivalent-structures (bo-eval-world-total-buildings world) 'photon-cannon)
                   (fp-ally-total-count fp 'photon-cannon))
               (zero? (ledger-committed-unit-count ledger 'photon-cannon)))
      (define node (lookup-sc2-tech-node 'photon-cannon))
      (define req
        (ledger-request 'photon-cannon 'bo 'T0-survival 'build
                        (sc2-tech-node-min-cost node) (sc2-tech-node-gas-cost node) 0
                        'worker (tech-node-slot-duration-sec node) 1 home 'early-pool-main-cannon))
      (hash-set! directives-ht 'photon-cannon (bo-directives #f 0 #f 'main #f #t))
      (unless (ledger-try-commit! ledger req)
        (ledger-reserve! ledger req))))
  ;; W65-P0-2 + W67-P0-1: Protoss Main mineral-line Shield Battery under >= 3 early Reapers or 3-Rax Reaper before 5:00.
  (when (and (eq? race 'Protoss)
             (<= frame EARLY-REAPER-RUSH-MAX-FRAME)
             (or (>= e-reaper-bo PROTOSS-REAPER-BATTERY-MIN-REAPERS)
                 protoss-reaper-rush-bo?)
             (> (count-equivalent-structures (bo-eval-world-ready-buildings world) 'cybernetics-core) 0))
    (define main-xy-pb (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f)))
    (define has-main-batt-bo?
      (or (for/or ([cr (in-list (ledger-committed-requests ledger))])
            (eq? (ledger-request-id cr) 'shield-battery))
          (for/or ([rv (in-list (resource-ledger-reservations ledger))])
            (eq? (ledger-request-id (ledger-reservation-req rv)) 'shield-battery))
          (if (and (frame-perception? fp)
                   (pair? main-xy-pb) (real? (car main-xy-pb)) (real? (cdr main-xy-pb)))
              (fp-grid-ormap-within
               (frame-perception-ally-all-grid fp)
               (exact->inexact (car main-xy-pb))
               (exact->inexact (cdr main-xy-pb))
               16.0 ; physics: 16.0t Main mineral-line Shield Battery coverage radius
               (lambda (e _d2) (eq? (fp-entry-sym e) 'shield-battery))
               #:include-bldgs? #t)
              (> (count-equivalent-structures (bo-eval-world-total-buildings world) 'shield-battery) 0))))
    (unless has-main-batt-bo?
      (define sbnode-bo (lookup-sc2-tech-node 'shield-battery))
      (when sbnode-bo
        (hash-set! directives-ht 'shield-battery (bo-directives #f 0 #f 'main #f #t))
        (define sbreq-bo
          (ledger-request 'shield-battery 'bo 'T0-survival 'build
                          (sc2-tech-node-min-cost sbnode-bo) (sc2-tech-node-gas-cost sbnode-bo) 0
                          'worker (tech-node-slot-duration-sec sbnode-bo) 1 main-xy-pb
                          'reaper-rush-main-battery))
        (unless (ledger-try-commit! ledger sbreq-bo)
          (ledger-reserve! ledger (struct-copy ledger-request sbreq-bo [tier 'T1-core]))))))
  ;; Fill ALL open Gateway / WarpGate slots with Stalkers (or Adepts when 25..49G) up to 6 standing defenders.
  (when (and (or defer-robo-vs-mass-reapers? protoss-reaper-rush-bo?)
             (> (count-equivalent-structures (bo-eval-world-ready-buildings world) 'cybernetics-core) 0))
    (define init-ranged-pr (protoss-reaper-rush-ranged-count (bo-eval-world-live-units world)))
    (let loop-ranged ([have-r init-ranged-pr])
      (when (< have-r PROTOSS-REAPER-STAB-RANGED)
        (define p-def-sym
          (if (and (< (resource-ledger-avail-gas ledger) 50) ; sc2-constant: Stalker requires 50G; Adept requires 25G
                   (>= (resource-ledger-avail-gas ledger) 25)) ; sc2-constant: 25G Adept gas cost
              'adept
              'stalker))
        (define snode (lookup-sc2-tech-node p-def-sym))
        (define sslot (and snode (resolve-producer-slot-for-node ledger p-def-sym)))
        (when (and snode sslot (> (ledger-open-slot-count ledger sslot) 0))
          (when (ledger-try-commit!
                 ledger
                 (ledger-request p-def-sym 'bo 'T0-survival (tech-node-action-kind snode)
                                 (sc2-tech-node-min-cost snode) (sc2-tech-node-gas-cost snode)
                                 (sc2-tech-node-supply-cost snode) sslot
                                 (tech-node-slot-duration-sec snode) 1 #f 'anti-reaper-stalker))
            (loop-ranged (add1 have-r)))))))
  ;; W67-P0-1: Promote T0-survival Gateway #2 and Gateway #3 (up to 3 total Gateways) ahead of
  ;; expand / excess pylon bloat so Gateway throughput scales from 1 -> 3 Stalkers per cycle.
  (when (and protoss-reaper-rush-bo?
             (> (count-equivalent-structures (bo-eval-world-ready-buildings world) 'pylon) 0)
             (> (count-equivalent-structures
                 (bo-eval-world-total-buildings (world-with-ledger-commits world ledger))
                 'cybernetics-core)
                0))
    (define main-xy-gw (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f)))
    (define gwnode-pr (lookup-sc2-tech-node 'gateway))
    (when gwnode-pr
      (define init-gw-pr
        (count-equivalent-structures
         (bo-eval-world-total-buildings (world-with-ledger-commits world ledger))
         'gateway))
      (let loop-gw ([tot-gw init-gw-pr])
        (when (< tot-gw PROTOSS-REAPER-TARGET-GATEWAYS)
          (hash-set! directives-ht 'gateway (bo-directives #f 0 #f 'main #f #t))
          (define gwreq-pr
            (ledger-request 'gateway 'bo 'T0-survival 'build
                            (sc2-tech-node-min-cost gwnode-pr) 0 0 'worker
                            (tech-node-slot-duration-sec gwnode-pr) 1 main-xy-gw
                            'reaper-rush-accel-gateway))
          (cond
            [(ledger-try-commit! ledger gwreq-pr)
             (loop-gw (add1 tot-gw))]
            [else
             (define open-gw-pr
               (+ (ledger-open-slot-count ledger 'gateway)
                  (ledger-open-slot-count ledger 'warp-gate)))
             (define gw-resv-tier (if (= open-gw-pr 0) 'T0-survival 'T1-core))
             (ledger-reserve! ledger (struct-copy ledger-request gwreq-pr [tier gw-resv-tier]))])))))
  ;; Terran anti-Reaper immediate Factory Hellions (`factory-naked` / `factory-reactor`) BEFORE Bunker/Rax #2
  ;; so Hellion #1 never starves behind 150M Barracks #2 when Factory sits idle. Once Hellion #1 stands
  ;; (`live-hellions >= 1`) and >= 50G is ready on a bare Factory, yield `factory-naked` to attach `factory-reactor`
  ;; immediately for double Hellion lockdown!
  (define want-reaper-fac-reactor-now?
    (and confirmed-terran-reaper-rush-bo?
         (>= live-hellions-bo 1) ; physics: Hellion #1 already standing unlocks 36s Factory Reactor attachment
         (>= (count-equivalent-structures (bo-eval-world-ready-buildings world) 'factory) 1)
         (= (count-equivalent-structures (bo-eval-world-total-buildings world) 'factory-reactor) 0)
         (= (count-equivalent-structures (bo-eval-world-total-buildings world) 'factory-techlab) 0)
         (> (ledger-open-slot-count ledger 'factory-bare) 0)
         (>= (resource-ledger-avail-gas ledger) 50))) ; sc2-constant: 50G exact Factory Reactor gas cost
  (when (and defer-ftl-for-hellions?
             (not want-reaper-fac-reactor-now?)
             (> (ledger-open-slot-count ledger 'factory-naked) 0)
             (< live-hellions-bo TERRAN-REAPER-STAB-HELLIONS))
    (define hnode (lookup-sc2-tech-node 'hellion))
    (when hnode
      (ledger-try-commit!
       ledger
       (ledger-request 'hellion 'bo 'T0-survival 'train
                       (sc2-tech-node-min-cost hnode) (sc2-tech-node-gas-cost hnode)
                       (sc2-tech-node-supply-cost hnode) 'factory-naked
                       (tech-node-slot-duration-sec hnode) 1 #f 'anti-reaper-hellion))))
  (when (and confirmed-terran-reaper-rush-bo?
             (> (ledger-open-slot-count ledger 'factory-reactor) 0)
             (< live-hellions-bo TERRAN-REAPER-STAB-HELLIONS))
    (define hnode-rx (lookup-sc2-tech-node 'hellion))
    (when hnode-rx
      (define hbatch (min 2 (ledger-open-slot-count ledger 'factory-reactor)
                          (max 1 (- TERRAN-REAPER-STAB-HELLIONS live-hellions-bo))))
      (define hreq-rx
        (ledger-request 'hellion 'bo 'T0-survival 'train
                        (* hbatch (sc2-tech-node-min-cost hnode-rx))
                        (* hbatch (sc2-tech-node-gas-cost hnode-rx))
                        (* hbatch (sc2-tech-node-supply-cost hnode-rx))
                        'factory-reactor
                        (tech-node-slot-duration-sec hnode-rx) hbatch #f 'anti-reaper-hellion))
      (unless (ledger-try-commit! ledger hreq-rx)
        (when (> hbatch 1)
          (ledger-try-commit!
           ledger
           (ledger-request 'hellion 'bo 'T0-survival 'train
                           (sc2-tech-node-min-cost hnode-rx) (sc2-tech-node-gas-cost hnode-rx)
                           (sc2-tech-node-supply-cost hnode-rx) 'factory-reactor
                           (tech-node-slot-duration-sec hnode-rx) 1 #f 'anti-reaper-hellion))))))
  ;; W65-P0-2 (#5188643/#5188630): Main mineral-line / cliff-edge Bunker when >= 3 enemy Reapers breach Main,
  ;; accelerated 2nd Barracks (<= 3:15 / active Reaper rush), accelerated `factory-reactor` once Hellion #1 stands,
  ;; and immediate Marines on open Barracks slots (suppressing friendly Reaper mirror-feed!).
  (when confirmed-terran-reaper-rush-bo?
    (define w-rr (world-with-ledger-commits world ledger))
    (define tot-rr (bo-eval-world-total-buildings w-rr))
    (define rdy-rr (bo-eval-world-ready-buildings w-rr))
    (define main-xy-rr (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f)))
    (define reaper-breach-main-bo?
      (and (>= e-reaper-bo TERRAN-REAPER-BUNKER-MIN-REAPERS)
           (or real-home-threat?
               (and (frame-perception? fp) (fp-enemy-near-th-26? fp))
               (not (frame-perception? fp)))))
    (define open-def-rr?
      (> (+ (ledger-open-slot-count ledger 'barracks)
            (ledger-open-slot-count ledger 'barracks-naked)
            (ledger-open-slot-count ledger 'barracks-reactor)
            (ledger-open-slot-count ledger 'barracks-techlab)
            (ledger-open-slot-count ledger 'factory)
            (ledger-open-slot-count ledger 'factory-naked)
            (ledger-open-slot-count ledger 'factory-reactor))
         0))
    (when (and reaper-breach-main-bo?
               (>= (count-equivalent-structures rdy-rr 'barracks) 1)
               (= (count-equivalent-structures tot-rr 'bunker) 0))
      (define bknode-rr (lookup-sc2-tech-node 'bunker))
      (when bknode-rr
        (hash-set! directives-ht 'bunker (bo-directives #f 0 #f 'main #f #t))
        (define bkreq-rr
          (ledger-request 'bunker 'bo 'T0-survival 'build
                          (sc2-tech-node-min-cost bknode-rr) (sc2-tech-node-gas-cost bknode-rr) 0
                          'worker (tech-node-slot-duration-sec bknode-rr) 1 main-xy-rr
                          'reaper-rush-main-bunker))
        (unless (ledger-try-commit! ledger bkreq-rr)
          ;; Preserve w24-p2-9: never lock <150M Bunker escrow while Barracks/Factory can immediately train a defender!
          (when (and (not (and (< (resource-ledger-avail-min ledger) 150) open-def-rr?)) ; physics: < 150M with open defender slot trains Marine/Hellion first
                     (or (>= (resource-ledger-avail-min ledger) 100) ; sc2-constant: 100M Bunker cost
                         (>= live-marines-bo 2))) ; physics: >= 2 standing Marines before reserving Bunker
            (ledger-reserve! ledger (struct-copy ledger-request bkreq-rr [tier 'T1-core]))))))
    (define tot-rax-rr (count-equivalent-structures (bo-eval-world-total-buildings (world-with-ledger-commits world ledger)) 'barracks))
    (when (and (< tot-rax-rr 2) ; pro-data: accelerate 2nd Barracks (<= 3:15) vs 3-Rax Mass Reaper
               (>= (count-equivalent-structures rdy-rr 'supply-depot) 1))
      (define rnode-rr (lookup-sc2-tech-node 'barracks))
      (when rnode-rr
        (hash-set! directives-ht 'barracks (bo-directives #f 0 #f 'main #f #t))
        (define rreq-rr
          (ledger-request 'barracks 'bo 'T0-survival 'build
                          (sc2-tech-node-min-cost rnode-rr) 0 0 'worker
                          (tech-node-slot-duration-sec rnode-rr) 1 main-xy-rr
                          'reaper-rush-accel-rax2))
        (unless (ledger-try-commit! ledger rreq-rr)
          (when (and (<= frame TERRAN-REAPER-ACCEL-RAX2-FRAME)
                     (>= live-marines-bo 2) ; pro-data: keep >= 2 initial Marines before reserving 2nd Rax
                     (or (>= live-hellions-bo 1) (= (count-equivalent-structures tot-rr 'factory) 0)))
            (ledger-reserve! ledger (struct-copy ledger-request rreq-rr [tier 'T1-core]))))))
    (when (and (>= (count-equivalent-structures rdy-rr 'factory) 1)
               (>= live-hellions-bo 1) ; physics: Hellion #1 already standing before 36s Reactor lock on Factory #1
               (= (count-equivalent-structures tot-rr 'factory-reactor) 0)
               (= (count-equivalent-structures tot-rr 'factory-techlab) 0)
               (> (ledger-open-slot-count ledger 'factory-bare) 0))
      (define frnode-rr (lookup-sc2-tech-node 'factory-reactor))
      (when frnode-rr
        (define frreq-rr
          (ledger-request 'factory-reactor 'bo 'T0-survival 'addon
                          (sc2-tech-node-min-cost frnode-rr) (sc2-tech-node-gas-cost frnode-rr) 0
                          'factory-bare (tech-node-slot-duration-sec frnode-rr) 1 #f
                          'reaper-rush-factory-reactor))
        (unless (ledger-try-commit! ledger frreq-rr)
          (when (>= (resource-ledger-avail-gas ledger) 25) ; physics: >= 25G approaching 50G Factory Reactor cost
            (ledger-reserve! ledger (struct-copy ledger-request frreq-rr [tier 'T1-core]))))))
    ;; Fill open Barracks naked/reactor slots with Marines (never mirror-feed 50G Reapers!).
    (define mnode-rr (lookup-sc2-tech-node 'marine))
    (when mnode-rr
      (for ([bslot-rr (in-list '(barracks-reactor barracks-naked))])
        (define open-m-rr (ledger-open-slot-count ledger bslot-rr))
        (when (> open-m-rr 0)
          (define m-batch
            (min open-m-rr
                 (quotient (resource-ledger-avail-min ledger) (max 1 (sc2-tech-node-min-cost mnode-rr)))))
          (when (> m-batch 0)
            (ledger-try-commit!
             ledger
             (ledger-request 'marine 'bo 'T0-survival 'train
                             (* m-batch (sc2-tech-node-min-cost mnode-rr)) 0
                             (* m-batch (sc2-tech-node-supply-cost mnode-rr))
                             bslot-rr (tech-node-slot-duration-sec mnode-rr) m-batch #f
                             'anti-reaper-marine)))))
      ;; Guard open BarracksTechLab at 50..99M & >=50G so Step 6 cannot sneak a 50M/50G friendly Reaper.
      (when (and (> (ledger-open-slot-count ledger 'barracks-techlab) 0)
                 (>= (resource-ledger-avail-min ledger) (sc2-tech-node-min-cost mnode-rr))
                 (< (resource-ledger-avail-min ledger) 100) ; physics: < 100M cannot train Marauder; block 50M/50G Reaper mirror-feed
                 (>= (resource-ledger-avail-gas ledger) 50)) ; sc2-constant: 50G Reaper gas threshold
        (ledger-try-commit!
         ledger
         (ledger-request 'marine 'bo 'T0-survival 'train
                         (sc2-tech-node-min-cost mnode-rr) 0
                         (sc2-tech-node-supply-cost mnode-rr)
                         'barracks-techlab (tech-node-slot-duration-sec mnode-rr) 1 #f
                         'anti-reaper-marine)))))
  (define rush-post-bo
    (max (owm-inferred-proxy-rush-floor owm)
         (if sum (opponent-world-summary-rush-posterior-floor sum) 0.0)
         (let ([anch-bo (macro-step-input-anchors-xy input)])
           (if (and (hash? anch-bo) (real? (hash-ref anch-bo 'rush-posterior #f)))
               (exact->inexact (hash-ref anch-bo 'rush-posterior 0.0))
               0.0))
         (if (or (eq? eff-forced-posture 'defend-rush)
                 (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
                 (bo-scout-signals-enemy-1base-allin? scouts))
             0.75 ; pro-data: >= 0.70 early ground rush posterior
             0.0)))
  (define open-def-bo?
    (> (+ (ledger-open-slot-count ledger 'barracks)
          (ledger-open-slot-count ledger 'barracks-reactor)
          (ledger-open-slot-count ledger 'barracks-techlab)
          (ledger-open-slot-count ledger 'factory))
       0))
  (define contested-low-min-bo?
    (and (frame-perception? fp)
         (fp-enemy-near-th-26? fp)
         real-home-threat?
         (< (resource-ledger-avail-min ledger) 150) ; physics: < 150M leaves < 50M for Marine defender on open Barracks
         open-def-bo?))
  ;; W61-P0-1A (#5188423): Cap Terran proxy Barracks at 2 whenever home has 0 Barracks so neither
  ;; BO nor infra-scaler places a 3rd proxy Barracks while Main is undefended; if enemies breach
  ;; an undefended home perimeter, immediately build home-ramp SupplyDepot wall + home Barracks.
  (when (and (eq? race 'Terran) (>= proxy-rax-cnt-bo 2) (= home-rax-cnt-bo 0)) ; pro-data: cap proxy Barracks at 2 when 0 home Barracks exist
    (hash-set! directives-ht 'barracks (bo-directives #f 0 #f 'main #f #f)))
  (when (and terran-proxy-undefended-breach? (<= frame 7392)) ; pro-data: <= 5:30 undefended home breach bailout
    (define main-xy-hb (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f)))
    (when (= home-rax-cnt-bo 0) ; physics: 0 home Barracks -> build home defense Barracks first before extra Depots
      (define rnode-hb (lookup-sc2-tech-node 'barracks))
      (when rnode-hb
        (hash-set! directives-ht 'barracks (bo-directives #f 0 #f 'main #f #t))
        (define rreq-hb
          (ledger-request 'barracks 'bo 'T0-survival 'build
                          (sc2-tech-node-min-cost rnode-hb) 0 0 'worker
                          (tech-node-slot-duration-sec rnode-hb) 1 main-xy-hb 'home-defense-barracks))
        (unless (ledger-try-commit! ledger rreq-hb)
          (ledger-reserve! ledger rreq-hb))))
    (define-values (home-dep-cnt _proxy-dep-cnt) (fp-home-and-proxy-bldg-counts fp 'supply-depot anchors-bo))
    (define same-step-deps-hb
      (for/sum ([cr (in-list (ledger-committed-requests ledger))]
                #:when (eq? (ledger-request-id cr) 'supply-depot))
        (ledger-request-count cr)))
    (when (< (+ home-dep-cnt same-step-deps-hb) 2) ; physics: >= 2 home Depots close Terran Main ramp wall against Zerglings
      (define dnode-hb (lookup-sc2-tech-node 'supply-depot))
      (when dnode-hb
        (hash-set! directives-ht 'supply-depot (bo-directives #f 0 #f 'main #f #t))
        (define dreq-hb
          (ledger-request 'supply-depot 'bo 'T0-survival 'build
                          (sc2-tech-node-min-cost dnode-hb) 0 0 'worker
                          (tech-node-slot-duration-sec dnode-hb) 1 main-xy-hb 'home-ramp-wall-depot))
        (unless (ledger-try-commit! ledger dreq-hb)
          (ledger-reserve! ledger dreq-hb)))))
  (when (and (eq? race 'Zerg) (frame-perception? fp)
             (>= (fp-enemy-count fp 'banshee) 2) ; physics: paired Banshees
             (not (bo-scout-signals-enemy-worker-rush? scouts)))
    (respond-to-banshee-pair! ledger (world-with-ledger-commits world ledger) fp anchors-bo))
  ;; Multi-Reaper openings call for a Queen on each mineral line, then
  ;; a third when the wave is confirmed. A single scout is insufficient.
  (when (and (eq? race 'Zerg)
             (>= (bo-eval-world-total-bases world) 2) ; physics: natural started
             (> (count-equivalent-structures (bo-eval-world-ready-buildings world) 'spawning-pool) 0)
             (> (ledger-open-slot-count ledger 'townhall-any) 0))
    (define reapers (zerg-reaper-defense-count sum fp e-rax-bo e-reaper-bo))
    (define reaper-defense?
      (and (<= frame BO-EARLY-RUSH-UNIT-MAX-FR)
           (not (bo-scout-signals-enemy-worker-rush? scouts))
           (or (>= reapers 2) ; pro-data: multi-Reaper rush
               (and (>= e-rax-bo 2) ; pro-data: second Barracks supports continued Reaper production
                    (zero? (+ e-rax-tl-bo e-rax-rx-bo e-marauder-bo))
                    (or (positive? reapers)
                        (and sum (= conf-eb-grad 1)
                             (>= (opponent-world-summary-confirmed-geysers sum) 2))))))) ; physics: both main gases
    (define w (world-with-ledger-commits world ledger))
    (define queen (lookup-sc2-tech-node 'queen))
    ;; In 94 pro ZvTs with one Reaper by 3:00, the median third Queen
    ;; finished at 3:15. Keep that normal build step ahead of Lair tech.
    (define third-queen-due?
      (and (= reapers 1)
           (eq? enemy-race 'Terran)
           (not (bo-cheese-meta? prelim-cm))
           (not (bo-scout-signals-enemy-worker-rush? scouts))
           (>= (bo-eval-world-ready-bases w) 2)
           (= (ht-int (bo-eval-world-produced-units w) 'queen) 2)
           (<= (- (SC2-SECONDS->FRAMES 195.0) (sc2-tech-node-build-frames queen))
               frame BO-EARLY-RUSH-UNIT-MAX-FR)))
    (define needed
      (cond
        [reaper-defense?
         ;; In 32 of 36 pro ZvT openings facing 3+ early Reapers, two Queens
         ;; finished by 2:45. The same number had three by 3:35.
         (- (if (>= reapers 3) 3 2) ; pro-data: two-base defense and reinforcement
            (ht-int (bo-eval-world-live-units w) 'queen))]
        [third-queen-due? 1]
        ;; A safe direct handoff can skip the followup build's first inject Queen.
        [(and cheese-followup-active? eff-handoff?
              (not real-home-threat?)
              (not (memq eff-forced-posture '(defend-worker-rush defend-rush)))
              (zero? (ht-int (bo-eval-world-produced-units w) 'queen))) 1]
        [else 0]))
    (for/and ([i (in-range needed)]
              #:break (or (zero? (ledger-open-slot-count ledger 'townhall-any))
                          (< (resource-ledger-avail-supply ledger) (sc2-tech-node-supply-cost queen))))
      (define req
        (ledger-request 'queen 'bo (if reaper-defense? 'T0-survival 'T1-core) 'train
                        (sc2-tech-node-min-cost queen) (sc2-tech-node-gas-cost queen)
                        (sc2-tech-node-supply-cost queen) 'townhall-any
                        (tech-node-slot-duration-sec queen) 1 #f
                        (cond [reaper-defense? 'reaper-defense-queen]
                              [third-queen-due? 'third-queen]
                              [else 'post-bailout-inject])))
      ;; Reserve only the next affordable Queen, then reconsider on the next frame.
      (or (ledger-try-commit! ledger req)
          (begin (ledger-reserve! ledger req) #f))))
  ;; Let the active opening own each request once, including its savings.
  (define (opening-owns? sym)
    (for/or ([step (in-list eff-frontier-steps)])
      (eq? (bo-step-target-sym step) sym)))
  ;; Use the same recovery request on either side of the expansion.
  ;; An exposed natural can wait while the first Factory comes online.
  (when (and (eq? race 'Terran)
             cheese-followup-active?
             core-prereqs-ok?
             (<= frame 4704) ; pro-data: <= 3:30 (4704f) post-bailout Factory transition window
             (not under-home-pressure?)
             (not (eq? eff-forced-posture 'defend-worker-rush))
             (or (and protect-fallback-factory? (not (opening-owns? 'factory)))
                 (>= (bo-eval-world-total-bases (world-with-ledger-commits world ledger)) 2))
             (= (count-equivalent-structures (bo-eval-world-total-buildings (world-with-ledger-commits world ledger)) 'factory) 0))
    (define w-tfac (world-with-ledger-commits world ledger))
    (define tot-tfac (bo-eval-world-total-buildings w-tfac))
    (define rdy-tfac (bo-eval-world-ready-buildings w-tfac))
    (define main-xy-tfac (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f)))
    (cond
      [(= (count-equivalent-structures tot-tfac 'refinery) 0)
       (define gnode-tf (lookup-sc2-tech-node 'refinery))
       (when gnode-tf
         (define greq-tf
           (ledger-request 'refinery 'bo 'T1-core 'build
                           (sc2-tech-node-min-cost gnode-tf) 0 0 'worker
                           (tech-node-slot-duration-sec gnode-tf) 1 #f 'post-bailout-refinery))
         (unless (ledger-try-commit! ledger greq-tf)
           (ledger-reserve! ledger greq-tf)))]
      [(> (count-equivalent-structures rdy-tfac 'barracks) 0)
       (define fnode-tf (lookup-sc2-tech-node 'factory))
       (when fnode-tf
         (hash-set! directives-ht 'factory (bo-directives #f 0 #f 'main #f #t))
         (define freq-tf
           (ledger-request 'factory 'bo 'T1-core 'build
                           (sc2-tech-node-min-cost fnode-tf) (sc2-tech-node-gas-cost fnode-tf) 0 'worker
                           (tech-node-slot-duration-sec fnode-tf) 1 main-xy-tfac 'post-bailout-factory))
         (unless (ledger-try-commit! ledger freq-tf)
           (when (>= (resource-ledger-avail-gas ledger) 50) ; physics: >= 50G nearing 100G Factory cost
             (ledger-reserve! ledger freq-tf))))]))
  ;; W69-P1-4: Terran post-bailout macro recovery hygiene:
  ;; 1. Cap post-bailout Starports at 1 until 3rd CC and 5 Barracks are established (unless enemy air confirmed).
  ;; 2. Prioritize Natural CC (< 2 bases) and 3-to-5 Barracks Bio backbone ahead of extraneous Starports.
  ;; 3. Enforce Depot supply headroom against live production wave demand so post-bailout never supply-blocks.
  (define terran-cyclone-active-or-followup?
    (and (eq? race 'Terran)
         (or cheese-followup-active?
             (and (bo-playbook? next-pb)
                  (eq? (bo-playbook-id next-pb) 'tvp-1base-2gas-cyclone)))))
  (when (and (eq? race 'Terran)
             (or cheese-followup-active?
                 (and eff-handoff?
                      (bo-playbook? next-pb)
                      (eq? (bo-playbook-id next-pb) 'tvp-1base-2gas-cyclone))))
    (define w-trec (world-with-ledger-commits world ledger))
    (define tot-trec (bo-eval-world-total-buildings w-trec))
    (define rdy-trec (bo-eval-world-ready-buildings w-trec))
    (define tot-tbases (bo-eval-world-total-bases w-trec))
    (define tot-trax (count-equivalent-structures tot-trec 'barracks))
    (define tot-tsp (count-equivalent-structures tot-trec 'starport))
    (define main-xy-trec (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f)))
    (when (and (>= tot-tsp 1) ; physics: >= 1 Starport already built or in progress
               (or (< tot-tbases 3) ; pro-data: cap post-bailout Starports at 1 until 3rd CC
                   (< tot-trax 5)) ; pro-data: and 5-Barracks Bio backbone established
               (not enemy-confirmed-air-bo?))
      (ledger-add-step-refusal! ledger 'starport))
    (when (and cheese-followup-active?
               core-prereqs-ok?
               (not under-home-pressure?)
               (not (memq eff-forced-posture '(defend-worker-rush defend-rush))))
      (cond
        [(< tot-tbases 2)
         (define ccnode-tr (lookup-sc2-tech-node 'command-center))
         (when ccnode-tr
           (define ccreq-tr
             (ledger-request 'command-center 'bo 'T1-core 'expand
                             (sc2-tech-node-min-cost ccnode-tr) 0 0 'worker
                             (tech-node-slot-duration-sec ccnode-tr) 1
                             (and (hash? anchors-bo) (hash-ref anchors-bo 'natural #f))
                             'post-bailout-natural-cc))
           (unless (ledger-try-commit! ledger ccreq-tr)
             (ledger-reserve! ledger ccreq-tr)))]
        [else
         (define target-trax
           (if (or (>= tot-tbases 3)
                   (>= (bo-eval-world-workers w-trec) (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE))) ; physics: 2-base mineral saturation -> 5-Rax convergence
               5 ; pro-data: 5-Barracks Bio convergence on 3rd CC or 2-base saturation
               3)) ; pro-data: 3-Barracks Bio foundation on 2 bases
         (define hold-for-bio-tl-upg?
           (and (> (ledger-open-slot-count ledger 'barracks-techlab-research) 0)
                (>= (resource-ledger-avail-gas ledger) 100) ; sc2-constant: 100G Stimpack / Combat Shield cost
                (< (resource-ledger-avail-min ledger) 350) ; physics: preserve 100M Stim/Shield + 100M SCVs before 150M Barracks #3
                (or (and (not (memq 'stimpack (bo-eval-world-researched-upgrades w-trec)))
                         (not (memq 'stimpack (bo-eval-world-pending-upgrades w-trec))))
                    (and (not (memq 'combat-shield (bo-eval-world-researched-upgrades w-trec)))
                         (not (memq 'combat-shield (bo-eval-world-pending-upgrades w-trec)))))))
         (when (and (< tot-trax target-trax)
                    (not hold-for-bio-tl-upg?)
                    (> (count-equivalent-structures rdy-trec 'supply-depot) 0))
           (define rnode-tr (lookup-sc2-tech-node 'barracks))
           (when rnode-tr
             (hash-set! directives-ht 'barracks (bo-directives #f 0 #f 'main #f #t))
             (define rreq-tr
               (ledger-request 'barracks 'bo 'T1-core 'build
                               (sc2-tech-node-min-cost rnode-tr) 0 0 'worker
                               (tech-node-slot-duration-sec rnode-tr) 1 main-xy-trec
                               'post-bailout-barracks))
             (unless (ledger-try-commit! ledger rreq-tr)
               (when (and (>= tot-tsp 1)
                          (< tot-trax 3) ; pro-data: reserve Barracks #2..#3 ahead of surplus tech
                          (>= (resource-ledger-avail-min ledger) 100)) ; physics: >= 100M nearing 150M Barracks cost
                 (ledger-reserve! ledger rreq-tr)))))])))
  (when (and terran-cyclone-active-or-followup?
             (< (macro-step-input-supply-cap input) SC2-MAX-SUPPLY)
             (>= (macro-step-input-supply-used input) 28)) ; pro-data: >= 28 supply post-opening Depot headroom guard
    (define w-tsup (world-with-ledger-commits world ledger))
    (define tot-tsup (bo-eval-world-total-buildings w-tsup))
    (define rdy-tsup (bo-eval-world-ready-buildings w-tsup))
    (define in-prog-deps-tr
      (max 0 (- (count-equivalent-structures tot-tsup 'supply-depot)
                (count-equivalent-structures rdy-tsup 'supply-depot))))
    (define eff-free-sup-tr
      (+ (- (macro-step-input-supply-cap input) (macro-step-input-supply-used input))
         (* 8 in-prog-deps-tr))) ; sc2-constant: 8 supply per Supply Depot
    (define wave-demand-tr
      (+ (* 2 (count-equivalent-structures tot-tsup 'barracks)) ; physics: ~2 supply/cycle per Barracks
         (* 2 (count-equivalent-structures tot-tsup 'factory)) ; physics: ~2 supply/cycle per Factory
         (* 2 (count-equivalent-structures tot-tsup 'starport)) ; physics: ~2 supply/cycle per Starport
         (bo-eval-world-total-bases w-tsup))) ; physics: 1 SCV/cycle per Command Center
    (define target-hm-tr (max 6 (min 14 wave-demand-tr))) ; governor-param: 6..14 supply Depot lead buffer
    (when (< eff-free-sup-tr target-hm-tr)
      (define dnode-tr (lookup-sc2-tech-node 'supply-depot))
      (when dnode-tr
        (define dreq-tr
          (ledger-request 'supply-depot 'bo 'T0-survival 'build
                          (sc2-tech-node-min-cost dnode-tr) 0 0 'worker
                          (tech-node-slot-duration-sec dnode-tr) 1 #f
                          'post-bailout-supply-headroom))
        (unless (ledger-try-commit! ledger dreq-tr)
          (ledger-reserve! ledger dreq-tr)))))
  ;; W69-P1-4: Protoss post-bailout 2-base 4-Gate + Robo + uninterrupted Probe recovery:
  ;; prevents graduated Protoss cheese (e.g. pvp-proxy-robo-immortal) from lagging in Probes
  ;; or stalling on < 4 Gateways while detouring into Stargate / 2nd Robo on 2 bases.
  (when (and (eq? race 'Protoss)
             cheese-followup-active?
             core-prereqs-ok?
             (not (eq? eff-forced-posture 'defend-worker-rush)))
    (define w-prec0 (world-with-ledger-commits world ledger))
    (define tot-prec0 (bo-eval-world-total-buildings w-prec0))
    (define tot-pbases0 (bo-eval-world-total-bases w-prec0))
    (define main-xy-prec (and (hash? anchors-bo) (hash-ref anchors-bo 'main #f)))
    (define nat-xy-prec (and (hash? anchors-bo) (hash-ref anchors-bo 'natural #f)))
    (when (not under-home-pressure?)
      (define pnode-pr (lookup-sc2-tech-node 'probe))
      (when pnode-pr
        (define pcost-pr (max 1 (sc2-tech-node-min-cost pnode-pr)))
        ;; Evacuating a mineral line cuts income without freeing worker supply.
        (define cur-probes-pr
          (+ (effective-worker-count-with-th-orders input)
             (ledger-committed-unit-count ledger 'probe)))
        (define tot-passim-pr (max 2 (count-equivalent-structures tot-prec0 'assimilator)))
        (define sat-ceil-pr
          (min (+ (* 3 SC2-IDEAL-WORKERS-PER-MINERAL-LINE)
                  (* 6 SC2-IDEAL-WORKERS-PER-GEYSER)) ; physics: 3-base full Probe saturation ceiling (66 Probes)
               (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE tot-pbases0)
                  (* SC2-IDEAL-WORKERS-PER-GEYSER tot-passim-pr))))
        (define open-nx-pr (ledger-open-slot-count ledger 'townhall-any))
        (define avail-m-pr (resource-ledger-avail-min ledger))
        (define avail-s-pr (resource-ledger-avail-supply ledger))
        (define hold-nat-sprint-pr?
          (and (< tot-pbases0 2)
               (not hold-exposed-natural?)
               (not (eq? eff-forced-posture 'defend-rush))
               (>= avail-m-pr 300))) ; physics: >= 300M on 1 base sprints directly into 400M Natural Nexus
        (when (and (> open-nx-pr 0)
                   (< cur-probes-pr sat-ceil-pr)
                   (>= avail-m-pr pcost-pr)
                   (>= avail-s-pr 1)
                   (not hold-nat-sprint-pr?))
          (define pbatch-pr
            (min open-nx-pr
                 (quotient avail-m-pr pcost-pr)
                 avail-s-pr
                 (- sat-ceil-pr cur-probes-pr)))
          (when (> pbatch-pr 0)
            (ledger-try-commit!
             ledger
             (ledger-request 'probe 'bo 'T1-core 'train
                             (* pbatch-pr pcost-pr) 0
                             (* pbatch-pr (sc2-tech-node-supply-cost pnode-pr))
                             'townhall-any (tech-node-slot-duration-sec pnode-pr)
                             pbatch-pr #f 'post-bailout-probe-recovery))))))
    (define w-prec1 (world-with-ledger-commits world ledger))
    (define tot-prec1 (bo-eval-world-total-buildings w-prec1))
    (define rdy-prec1 (bo-eval-world-ready-buildings w-prec1))
    (define tot-pbases1 (bo-eval-world-total-bases w-prec1))
    (cond
      [(and (< tot-pbases1 2)
            (not under-home-pressure?)
            (not (eq? eff-forced-posture 'defend-rush)))
       (define nxnode-pr (lookup-sc2-tech-node 'nexus))
       (when nxnode-pr
         (define nxreq-pr
           (ledger-request 'nexus 'bo 'T1-core 'expand
                           (sc2-tech-node-min-cost nxnode-pr) 0 0 'worker
                           (tech-node-slot-duration-sec nxnode-pr) 1 nat-xy-prec
                           'post-bailout-natural-nexus))
         (unless (ledger-try-commit! ledger nxreq-pr)
           (ledger-reserve! ledger nxreq-pr)))]
      [(>= tot-pbases1 2)
       (when (and (= (count-equivalent-structures tot-prec1 'robotics-facility) 0)
                  (> (count-equivalent-structures rdy-prec1 'cybernetics-core) 0)
                  (not under-home-pressure?))
         (define rbnode-pr (lookup-sc2-tech-node 'robotics-facility))
         (when rbnode-pr
           (hash-set! directives-ht 'robotics-facility (bo-directives #f 0 #f 'main #f #t))
           (define rbreq-pr
             (ledger-request 'robotics-facility 'bo 'T1-core 'build
                             (sc2-tech-node-min-cost rbnode-pr) (sc2-tech-node-gas-cost rbnode-pr) 0 'worker
                             (tech-node-slot-duration-sec rbnode-pr) 1 main-xy-prec
                             'post-bailout-robo))
           (unless (ledger-try-commit! ledger rbreq-pr)
             (when (>= (resource-ledger-avail-gas ledger) 50) ; physics: >= 50G approaching 100G Robo cost
               (ledger-reserve! ledger rbreq-pr)))))
       (define target-pgw (if (>= tot-pbases1 3) 6 4)) ; pro-data: 4-Gate + Robo on 2 bases, 6-Gate on 3+ bases
       (define gwnode-prec (lookup-sc2-tech-node 'gateway))
       ;; Don't spend the next reinforcement on extra production capacity.
       ;; Leave room for one trainable unit, not one per idle facility.
       ;; The composition solver still decides what to train or save for.
       (define reinforcement-minerals
         (if (and (= tot-pbases1 2)
                  (or (< (bo-eval-world-ready-bases w-prec1) tot-pbases1)
                      (< standing-combat-sup (pro-target-army-supply-at race enemy-race frame))))
             (for/fold ([cost 0]) ([unit '(immortal void-ray oracle phoenix)])
               (define node (lookup-sc2-tech-node unit))
               (define slot (sc2-tech-node-producer-slot node))
               (if (and (> (count-equivalent-structures rdy-prec1 slot) 0)
                        (> (ledger-open-slot-count ledger slot) 0)
                        (>= (resource-ledger-avail-gas ledger) (sc2-tech-node-gas-cost node))
                        (>= (resource-ledger-avail-supply ledger) (sc2-tech-node-supply-cost node)))
                   (max cost (sc2-tech-node-min-cost node))
                   cost))
             0))
       (when (and gwnode-prec
                  (> (count-equivalent-structures rdy-prec1 'pylon) 0))
         (let loop-pgw ([added 0])
           (define cur-pgw
             (count-equivalent-structures
              (bo-eval-world-total-buildings (world-with-ledger-commits world ledger))
              'gateway))
           (when (and (< added 2) ; governor-param: at most 2 concurrent post-bailout Gateways per step
                      (< cur-pgw target-pgw)
                      (>= (resource-ledger-avail-min ledger)
                          (+ (sc2-tech-node-min-cost gwnode-prec)
                             (if (< cur-pgw 2) 0 reinforcement-minerals)))) ; pro-data: keep the opening Gateway pair
             (hash-set! directives-ht 'gateway (bo-directives #f 0 #f 'main #f #t))
             (when (ledger-try-commit!
                    ledger
                    (ledger-request 'gateway 'bo 'T1-core 'build
                                    (sc2-tech-node-min-cost gwnode-prec) 0 0 'worker
                                    (tech-node-slot-duration-sec gwnode-prec) 1 main-xy-prec
                                    'post-bailout-gateway))
               (loop-pgw (add1 added))))))
       (define w-prec2 (world-with-ledger-commits world ledger))
       (define tot-prec2 (bo-eval-world-total-buildings w-prec2))
       (when (and (eq? enemy-race 'Protoss)
                  (< (count-equivalent-structures tot-prec2 'gateway) 4) ; pro-data: reach 4-Gate foundation before Stargate or 2nd Robo
                  (not enemy-confirmed-air-bo?))
         (ledger-add-step-refusal! ledger 'stargate)
         (when (>= (count-equivalent-structures tot-prec2 'robotics-facility) 1)
           (ledger-add-step-refusal! ledger 'robotics-facility)))])
    (when (and (< (macro-step-input-supply-cap input) SC2-MAX-SUPPLY)
               (>= (macro-step-input-supply-used input) 28)) ; pro-data: >= 28 supply post-opening Pylon headroom guard
      (define w-psup (world-with-ledger-commits world ledger))
      (define tot-psup (bo-eval-world-total-buildings w-psup))
      (define rdy-psup (bo-eval-world-ready-buildings w-psup))
      (define in-prog-pyls-pr
        (max 0 (- (count-equivalent-structures tot-psup 'pylon)
                  (count-equivalent-structures rdy-psup 'pylon))))
      (define eff-free-sup-pr
        (+ (- (macro-step-input-supply-cap input) (macro-step-input-supply-used input))
           (* 8 in-prog-pyls-pr))) ; sc2-constant: 8 supply per Pylon
      (define wave-demand-pr
        (+ (* 2 (count-equivalent-structures tot-psup 'gateway)) ; physics: ~2 supply/cycle per Gateway/WarpGate
           (* 2 (count-equivalent-structures tot-psup 'robotics-facility)) ; physics: ~2..4 supply/cycle per Robo
           (bo-eval-world-total-bases w-psup))) ; physics: 1 Probe/cycle per Nexus
      (define target-hm-pr (max 6 (min 14 wave-demand-pr))) ; governor-param: 6..14 supply Pylon lead buffer
      (when (< eff-free-sup-pr target-hm-pr)
        (define pynode-pr (lookup-sc2-tech-node 'pylon))
        (when pynode-pr
          (define pyreq-pr
            (ledger-request 'pylon 'bo 'T0-survival 'build
                            (sc2-tech-node-min-cost pynode-pr) 0 0 'worker
                            (tech-node-slot-duration-sec pynode-pr) 1 #f
                            'post-bailout-supply-headroom))
          (unless (ledger-try-commit! ledger pyreq-pr)
            (ledger-reserve! ledger pyreq-pr))))))
  (define active-unbreached-proxy-bunker-cheese?
    (and (bo-playbook? next-pb)
         (bo-cheese-meta? (bo-playbook-cheese-meta next-pb))
         (not eff-handoff?)
         (= home-invade-combat-cnt 0)
         (not under-home-pressure?)
         (not (memq eff-forced-posture '(defend-rush defend-worker-rush)))
         (not (not (memq 'bunker (bo-cheese-meta-proxy-buildings (bo-playbook-cheese-meta next-pb)))))))
  (when (and (eq? race 'Terran)
             (<= frame 7392) ; pro-data: <= 5:30 early ground rush front-Bunker window
             (not confirmed-terran-reaper-rush-bo?) ; physics: W65-P0-2 Main Bunker handler above owns confirmed Mass Reaper rush
             (not active-unbreached-proxy-bunker-cheese?)
             (not (bo-scout-signals-enemy-worker-rush? scouts))
             (not contested-low-min-bo?)
             (>= (count-equivalent-structures (bo-eval-world-ready-buildings world) 'barracks) 1)
             (= (count-equivalent-structures (bo-eval-world-total-buildings world) 'bunker) 0)
             (or (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
                 (and (<= est-eb 1)
                      (or (>= e-marauder-bo 2)
                          (and (>= rush-post-bo 0.70) ; governor-param: >= 0.70 1-base ground rush posterior triggers front Bunker
                               (or (< e-reaper-bo 2) (> e-marauder-bo 0)))))
                 (and (memq eff-branch-reason '(cheese-deflected-followup cheese-fallback-followup cheese-rush-defend))
                      (or (>= e-rax-bo 3) (>= (bo-ecnt 'marine) 6))) ; pro-data: post-proxy Home Bunker vs >= 3-Rax / >= 6-Marine flood
                 (and real-home-threat? (>= e-marauder-bo 2)))) ; pro-data: >= 2 Marauders attacking home warrants Bunker
    (define bnode (lookup-sc2-tech-node 'bunker))
    (when bnode
      (define b-anchors (macro-step-input-anchors-xy input))
      (define b-place (if (>= (bo-eval-world-ready-bases world) 2) 'natural 'main))
      (define b-xy (and (hash? b-anchors) (hash-ref b-anchors b-place #f)))
      (hash-set! directives-ht 'bunker (bo-directives #f 0 #f b-place #f #t))
      (define breq
        (ledger-request 'bunker 'bo 'T0-survival 'build
                        (sc2-tech-node-min-cost bnode) (sc2-tech-node-gas-cost bnode) 0
                        'worker (tech-node-slot-duration-sec bnode) 1 b-xy 'rush-front-bunker))
      (unless (ledger-try-commit! ledger breq)
        (ledger-reserve! ledger (struct-copy ledger-request breq [tier 'T1-core])))))
  (when (and (eq? race 'Zerg)
             (<= frame 7392) ; pro-data: <= 5:30 1-base Zerg rush-defense Queen + Spine hold window
             (eq? eff-forced-posture 'defend-rush)
             (not (bo-scout-signals-enemy-worker-rush? scouts))
             (>= (count-equivalent-structures (bo-eval-world-ready-buildings world) 'spawning-pool) 1)
             (or real-home-threat?
                 (bo-scout-signals-enemy-cannon-rush? scouts)
                 (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
                 (bo-scout-signals-enemy-early-pool? scouts)
                 (and (<= est-eb 1) ; physics: <= 1 enemy base rules out passive 2-base macro defender
                      (or (bo-scout-signals-enemy-1base-allin? scouts)
                          (eq? (bo-front-result-forced-posture raw-front) 'defend-rush)))))
    (define w-zdef (world-with-ledger-commits world ledger))
    (when (and (eq? enemy-race 'Zerg)
               (<= (bo-eval-world-total-bases w-zdef) 2) ; physics: main and natural opening
               (or (<= frame BO-EARLY-POOL-MAX-FRAME)
                   (and (bo-scout-signals-enemy-early-pool? scouts)
                        (< frame BO-EARLY-POOL-DEFENSE-END)))
               (bo-playbook? next-pb)
               (not eff-handoff?))
      (replace-opening-lings! ledger w-zdef next-pb fp anchors-bo standing-combat-sup))
    (when (<= (bo-eval-world-total-bases w-zdef) 1) ; physics: 1-base hold
      (when (and (= (count-equivalent-units (bo-eval-world-live-units w-zdef) 'queen) 0)
                 (> (ledger-open-slot-count ledger 'townhall-any) 0))
        (define qnode (lookup-sc2-tech-node 'queen))
        (when qnode
          (ledger-try-commit!
           ledger
           (ledger-request 'queen 'bo 'T0-survival 'train
                           (sc2-tech-node-min-cost qnode) (sc2-tech-node-gas-cost qnode)
                           (sc2-tech-node-supply-cost qnode) 'townhall-any
                           (tech-node-slot-duration-sec qnode) 1 #f 'rush-1base-queen))))
      (when (= (count-equivalent-structures (bo-eval-world-total-buildings w-zdef) 'spine-crawler) 0)
        (define spnode (lookup-sc2-tech-node 'spine-crawler))
        (when spnode
          (define sp-anchors (macro-step-input-anchors-xy input))
          (define sp-xy (and (hash? sp-anchors) (hash-ref sp-anchors 'main #f)))
          (hash-set! directives-ht 'spine-crawler (bo-directives #f 0 #f 'main #f #t))
          (define spreq
            (ledger-request 'spine-crawler 'bo 'T0-survival 'build
                            (sc2-tech-node-min-cost spnode) (sc2-tech-node-gas-cost spnode) 0
                            'worker (tech-node-slot-duration-sec spnode) 1 sp-xy 'rush-1base-spine))
          (unless (ledger-try-commit! ledger spreq)
            (ledger-reserve! ledger (struct-copy ledger-request spreq [tier 'T1-core])))))))

  ;; 3. Execute / reserve frontier steps when opening is still active
  (unless eff-handoff?
    (define rdy (bo-eval-world-ready-buildings world))
    (define tot (bo-eval-world-total-buildings world))
    (define units (bo-eval-world-live-units world))
    (define r-upgs (bo-eval-world-researched-upgrades world))
    (define p-upgs (bo-eval-world-pending-upgrades world))
    (define anchors (macro-step-input-anchors-xy input))
    (define fp-assigned-gas-harvesters
      (if (frame-perception? fp)
          (for/sum ([gb (in-list (frame-perception-ally-gas-bldgs fp))]
                    #:when (and (hash? gb)
                                (>= (exact->inexact (hash-ref gb 'build-progress 1.0))
                                    SC2-BUILD-COMPLETE-PROGRESS)))
            (ht-int gb 'assigned-harvesters 0))
          0))
    (define no-active-gas-harvesters?
      (and (<= (macro-step-input-gas-harvesters input) 0)
           (<= fp-assigned-gas-harvesters 0)
           (<= (resource-ledger-g-rate-sec ledger) 1e-6))) ; physics: 0 gas miners & 0 G/s cannot fund missing vespene

    ;; Law E.3: Prereq-First Followup & Destroyed-Core Recovery (`#5171502` + Reaper Cyber-snipe fix):
    ;; When recovering from cheese OR when a previously unlocked core tech prerequisite (`cybernetics-core`
    ;; or `spawning-pool`) is sniped down to 0 mid-opening, rebuild it at `'T1-core` before 400M `'expand`!
    (define core-prereq-destroyed-mid-bo?
      (and (>= frame 3360) ; pro-data: >= 2:30 (3360f) post-start core tech structure loss check
           (or (and (eq? race 'Protoss)
                    (= (count-equivalent-structures tot 'cybernetics-core) 0)
                    (or (memq 'warp-gate-research r-upgs)
                        (> (+ (count-equivalent-structures tot 'warp-gate)
                              (count-equivalent-structures tot 'robotics-facility)
                              (count-equivalent-structures tot 'twilight-council))
                           0)))
               (and (eq? race 'Zerg)
                    (= (count-equivalent-structures tot 'spawning-pool) 0)
                    (> (+ (count-equivalent-structures tot 'roach-warren)
                          (count-equivalent-structures tot 'baneling-nest)
                          (count-equivalent-structures tot 'lair))
                       0)))))
    ;; The active defense already schedules its own Core. Generic recovery
    ;; would spend ahead of the guard and discard the wall placement.
    (define defense-owns-core?
      (and defending-early-lings? (opening-owns? 'cybernetics-core)))
    (when (and (or cheese-followup-active? core-prereq-destroyed-mid-bo?)
               (not core-prereqs-ok?) (not defense-owns-core?) (not defense-owns-gateway?))
      (define core-seq
        (case race
          [(Protoss) '(gateway cybernetics-core assimilator warp-gate-research)]
          [(Terran)  '(supply-depot barracks orbital-command)]
          [else      '(spawning-pool)]))
      (for ([csym (in-list core-seq)]
            #:unless (and protect-fallback-factory? (eq? csym 'orbital-command)
                          (opening-owns? csym)))
        (define w-core (world-with-ledger-commits world ledger))
        (define tot-core (bo-eval-world-total-buildings w-core))
        (define units-core (bo-eval-world-live-units w-core))
        (define p-upgs-core (bo-eval-world-pending-upgrades w-core))
        (unless (tech-satisfied? csym rdy tot-core units-core r-upgs p-upgs-core 1)
          (define-values (c-act _cmiss)
            (resolve-prereq-chain csym rdy tot-core units-core r-upgs p-upgs-core))
          (when c-act
            (define cnode (lookup-sc2-tech-node c-act))
            (when cnode
              (define cslot (resolve-producer-slot-for-node ledger c-act))
              (define creq
                (ledger-request c-act
                                'bo
                                'T1-core
                                (tech-node-action-kind cnode)
                                (sc2-tech-node-min-cost cnode)
                                (sc2-tech-node-gas-cost cnode)
                                (sc2-tech-node-supply-cost cnode)
                                cslot
                                (tech-node-slot-duration-sec cnode)
                                1
                                #f
                                'cheese-recovery-core-prereq))
              (unless (ledger-try-commit! ledger creq)
                (define gas-blocked?
                  (and (> (sc2-tech-node-gas-cost cnode) (resource-ledger-avail-gas ledger))
                       no-active-gas-harvesters?))
                (unless gas-blocked?
                  (ledger-reserve! ledger creq))))))))

    ;; W48-OPEN-1 (#5186054): If a Protoss proxy cheese playbook has a ready `#:placement 'proxy` Pylon
    ;; step whose total count was falsely satisfied by a home/natural supply Pylon (0 actual Pylons
    ;; near `proxy-xy` or >28t beyond Main & Natural), commit/reserve the real proxy Pylon immediately
    ;; so the proxy Stargate / Robo never deadlocks in `'wait-warping`!
    (when (and (eq? race 'Protoss)
               (bo-playbook? next-pb)
               (bo-cheese-meta? (bo-playbook-cheese-meta next-pb))
               (< sec 210.0) ; pro-data: <210.0s active proxy Pylon establishment window
               (frame-perception? fp)
               (not (memq eff-forced-posture '(defend-worker-rush defend-rush))))
      (define ready-proxy-pylon-step
        (findf (lambda (s)
                 (and (eq? (bo-step-target-sym s) 'pylon)
                      (eq? (bo-step-directives-placement (bo-step-directives s)) 'proxy)
                      (bo-step-trigger-ready? s (world-with-ledger-commits world ledger))))
               (bo-playbook-steps next-pb)))
      (define earlier-cyber-pending?
        (and ready-proxy-pylon-step
             (= (count-equivalent-structures tot 'cybernetics-core) 0)
             (for/or ([s (in-list (bo-playbook-steps next-pb))])
               (and (eq? (bo-step-target-sym s) 'cybernetics-core)
                    (< (bo-step-index s) (bo-step-index ready-proxy-pylon-step))))))
      (when (and ready-proxy-pylon-step (not earlier-cyber-pending?))
        (define raw-pxy-inj (and (hash? anchors) (hash-ref anchors 'proxy #f)))
        (define main-xy-inj (and (hash? anchors) (hash-ref anchors 'main #f)))
        (define nat-xy-inj (and (hash? anchors) (hash-ref anchors 'natural #f)))
        (define mx-inj (if (and (pair? main-xy-inj) (real? (car main-xy-inj))) (exact->inexact (car main-xy-inj)) 32.0)) ; physics: 32.0t default main X
        (define my-inj (if (and (pair? main-xy-inj) (real? (cdr main-xy-inj))) (exact->inexact (cdr main-xy-inj)) 32.0)) ; physics: 32.0t default main Y
        (define nx-inj (if (and (pair? nat-xy-inj) (real? (car nat-xy-inj))) (exact->inexact (car nat-xy-inj)) 52.0)) ; physics: 52.0t default nat X
        (define ny-inj (if (and (pair? nat-xy-inj) (real? (cdr nat-xy-inj))) (exact->inexact (cdr nat-xy-inj)) 32.0)) ; physics: 32.0t default nat Y
        (define pxy-inj
          (and (pair? raw-pxy-inj) (real? (car raw-pxy-inj)) (real? (cdr raw-pxy-inj))
               (cons (exact->inexact (car raw-pxy-inj)) (exact->inexact (cdr raw-pxy-inj)))))
        (define agrid-inj (frame-perception-ally-all-grid fp))
        (define has-proxy-pylon-now?
          (or (and pxy-inj
                   (fp-grid-ormap-within
                    agrid-inj (car pxy-inj) (cdr pxy-inj) 24.0 ; physics: 24.0t proxy Pylon zone
                    (lambda (e _d2) (memq (fp-entry-sym e) '(pylon warp-prism-phasing)))
                    #:include-bldgs? #t))
              (let ([av-inj (spatial-grid-entries agrid-inj)])
                (for/or ([i (in-range (spatial-grid-count agrid-inj))])
                  (define ae (vector-ref av-inj i))
                  (and (memq (fp-entry-sym ae) '(pylon warp-prism-phasing))
                       (> (+ (sqr (- (fp-entry-x ae) mx-inj)) (sqr (- (fp-entry-y ae) my-inj))) 784.0) ; physics: >28.0t^2 from Main
                       (> (+ (sqr (- (fp-entry-x ae) nx-inj)) (sqr (- (fp-entry-y ae) ny-inj))) 784.0)))))) ; physics: >28.0t^2 from Natural
        (define pylon-committed-now?
          (ormap (lambda (cr) (eq? (ledger-request-id cr) 'pylon))
                 (ledger-committed-requests ledger)))
        (when (and pxy-inj (not has-proxy-pylon-now?) (not pylon-committed-now?))
          (define pnode-inj (lookup-sc2-tech-node 'pylon))
          (when pnode-inj
            (hash-set! directives-ht 'pylon (bo-directives #f 0 #f 'proxy #f #f))
            (define preq-inj
              (ledger-request 'pylon 'bo 'T1-core 'build
                              (sc2-tech-node-min-cost pnode-inj)
                              (sc2-tech-node-gas-cost pnode-inj)
                              0 'worker (tech-node-slot-duration-sec pnode-inj)
                              1 pxy-inj 'bo-proxy-pylon-ensure))
            (unless (ledger-try-commit! ledger preq-inj)
              (ledger-reserve! ledger preq-inj))))))

    (define active-base-breach?
      (and (frame-perception? fp)
           (fp-enemy-near-th-26? fp)
           real-home-threat?
           (>= home-val-34 BO-HOME-THREAT-VAL-34)))
    (define contested-base-breach?
      (and active-base-breach?
           (>= home-val-34
               (* BO-BREACH-CONTESTED-RATIO
                  (max BO-BREACH-MIN-DEFENDER-VAL (fp-ally-army-val fp))))))
    ;; Disjoint Natural-Expand Lookahead: when still on 1 base (`total-bases == 1`) in a non-cheese,
    ;; non-rush opening and ALL prior `'worker` building steps before the natural `'expand` step are
    ;; already started (e.g. PvP `[22 expand]` sitting behind `[@cyber stalker]` + `[@cyber warpgate]`
    ;; while `cybernetics-core` is completing), surface that ready `'expand` step onto `exec-steps`.
    (define w-pre-exec (world-with-ledger-commits world ledger))
    (define base-frontier (bo-front-result-frontier-steps front))
    (define disjoint-nat-expand-step
      (and (= (bo-eval-world-total-bases w-pre-exec) 1)
           (not cheese-followup-active?)
           (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
           (not eff-forced-posture)
           (not (memq (bo-playbook-archetype next-pb)
                      '(reactive-defense anti-rush defend-rush defensive-anti-allin)))
           (not (ormap (lambda (s) (eq? (bo-step-kind s) 'expand)) base-frontier))
           (let scan-nat ([rem (bo-playbook-steps next-pb)]
                          [prior-worker-pending? #f])
             (cond
               [(or (null? rem) prior-worker-pending?) #f]
               [else
                (define s (car rem))
                (cond
                  [(bo-step-satisfied? s w-pre-exec #f #f)
                   (scan-nat (cdr rem) prior-worker-pending?)]
                  [(eq? (bo-step-kind s) 'expand)
                   (and (bo-step-trigger-ready? s w-pre-exec)
                        (bo-step-prereqs-ready? s w-pre-exec)
                        s)]
                  [(eq? (bo-step-producer-slot s) 'worker)
                   #f]
                  [else
                   (scan-nat (cdr rem) #f)])]))))
    ;; W67-P0-1: Non-Proxy 2-Rax Natural Unlock on `PvT-ANTI-1BASE-PROXY`:
    ;; when enemy Barracks are scouted inside the enemy main (no proxy, no active home breach,
    ;; not 3-Rax Reaper), surface `[24 expand]` once Cyber Core is started so Natural does not
    ;; stall to 4:22 behind 2nd Stalker/Battery while floating minerals.
    (define pvt-nonproxy-nat-expand-step
      (and (not disjoint-nat-expand-step)
           (bo-playbook? next-pb)
           (eq? (bo-playbook-id next-pb) 'PvT-ANTI-1BASE-PROXY)
           (= (bo-eval-world-total-bases w-pre-exec) 1)
           (not protoss-reaper-rush-bo?)
           (not active-base-breach?)
           (not real-home-threat?)
           (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))
           (not (bo-scout-signals-enemy-worker-rush? scouts))
           (not (bo-scout-signals-enemy-cannon-rush? scouts))
           (> (count-equivalent-structures (bo-eval-world-total-buildings w-pre-exec) 'cybernetics-core) 0)
           (not (ormap (lambda (s) (eq? (bo-step-kind s) 'expand)) base-frontier))
           (findf (lambda (s)
                    (and (eq? (bo-step-kind s) 'expand)
                         (not (bo-step-satisfied? s w-pre-exec #f #f))
                         (bo-step-trigger-ready? s w-pre-exec)
                         (bo-step-prereqs-ready? s w-pre-exec)))
                  (bo-playbook-steps next-pb))))
    ;; W62-P0-1B: Disjoint staging lookahead for 2-base timing playbooks:
    ;; - Protoss `two-base-timing`: surface ready `charge` ('twilight-council) & `warp-prism` ('robotics-facility)
    ;;   alongside Gateway steps so WarpPrism & Charge never wait behind 6 Gateways (#5188729).
    ;; - Zerg `roach-ravager-timing`: surface ready `expand` ('worker) at >=3:50 on 2 bases alongside Larva morphs (#5187700).
    (define disjoint-timing-extra-steps
      (cond
        [(and (eq? race 'Protoss)
              (bo-playbook? next-pb)
              (eq? (bo-playbook-archetype next-pb) 'two-base-timing)
              (not eff-forced-posture))
         (filter (lambda (s)
                   (and (memq (bo-step-target-sym s) '(charge warp-prism))
                        (not (bo-step-satisfied? s w-pre-exec #f #f))
                        (bo-step-trigger-ready? s w-pre-exec)
                        (bo-step-prereqs-ready? s w-pre-exec)
                        (not (ormap (lambda (bf) (eq? (bo-step-target-sym bf) (bo-step-target-sym s))) base-frontier))))
                 (bo-playbook-steps next-pb))]
        [(and (eq? race 'Zerg)
              (bo-playbook? next-pb)
              (eq? (bo-playbook-archetype next-pb) 'roach-ravager-timing)
              (= (bo-eval-world-total-bases w-pre-exec) 2)
              (not eff-forced-posture))
         (filter (lambda (s)
                   (and (eq? (bo-step-kind s) 'expand)
                        (not (bo-step-satisfied? s w-pre-exec #f #f))
                        (bo-step-trigger-ready? s w-pre-exec)
                        (bo-step-prereqs-ready? s w-pre-exec)
                        (not (ormap (lambda (bf) (eq? (bo-step-kind bf) 'expand)) base-frontier))))
                 (bo-playbook-steps next-pb))]
        [else '()]))
    (define exec-steps
      (append base-frontier
              (if disjoint-nat-expand-step (list disjoint-nat-expand-step) '())
              (if pvt-nonproxy-nat-expand-step (list pvt-nonproxy-nat-expand-step) '())
              disjoint-timing-extra-steps))

    (let loop-steps ([steps exec-steps]
                     [blocked-slots (make-hasheq)])
      (unless (null? steps)
        (define step (car steps))
        (define raw-sym (bo-step-target-sym step))
        (define dirs (bo-step-directives step))
        (define par? (bo-step-directives-parallel? dirs))

        ;; Skip greedy `'expand` steps during cheese recovery until core prerequisites are started,
        ;; or pre-390s unscouted PvP 3rd Nexus while standing combat supply < 28!
        (define skip-expand-before-core-prereqs?
          (or (and cheese-followup-active?
                   (not core-prereqs-ok?)
                   (eq? (bo-step-kind step) 'expand))
              (and unscouted-pvp-b3-hold?
                   (eq? (bo-step-kind step) 'expand)
                   (>= (bo-eval-world-total-bases world) 2))))

        ;; `w18-tac-3` + W65-P0-2 guard: suppress friendly Reapers immediately under confirmed Mass Reaper
        ;; rush (never mirror-feed 50G Reapers into 3-Rax Reapers!), and never escrow gas/barracks for an
        ;; unproduced opening Reaper past 2:30 under pressure/fallback/2-base midgame.
        (define retire-late-reaper?
          (and (eq? raw-sym 'reaper)
               (or confirmed-terran-reaper-rush-bo?
                   (and (>= frame BO-LATE-SCOUT-RETIRE-FRAME) ; pro-data: >= 2:30 opening Reaper window expired
                        (or cheese-followup-active? ; pro-data: retire opening scout Reaper immediately on cheese fallback (#5185025)
                            under-home-pressure?
                            (bo-scout-signals-enemy-1base-allin? scouts)
                            (eq? eff-forced-posture 'defend-rush)
                            (>= (bo-eval-world-ready-bases world) 2)
                            (>= frame 4480)))))) ; pro-data: >= 3:20 or >= 2 ready bases retires unproduced opening Reaper

        ;; Under active home rush defense, yield greedy econ steps (`expand`, `orbital-command`,
        ;; `refinery`), and when contested/outnumbered inside 26t of our base (`contested-base-breach?`),
        ;; skip non-essential tech/air steps (such as `starport` / `raven`) even on reactive playbooks!
        (define reactive-defense-pb?
          (or (and (bo-front-result-branched-reason front)
                   (not cheese-followup-active?))
              (memq (bo-playbook-archetype next-pb) '(reactive-defense anti-rush defend-rush defensive-anti-allin))))
        (define skip-greedy-under-rush?
          (or (and confirmed-terran-reaper-rush-bo?
                   (or (memq raw-sym '(starport starport-techlab starport-reactor
                                       viking-fighter viking medivac banshee liberator raven
                                       siege-tank))
                       (and (eq? raw-sym 'factory-techlab) (not (eq? raw-sym 'cyclone)))))
              (and defer-ftl-for-hellions?
                   (eq? raw-sym 'factory-techlab))
              (and protoss-reaper-rush-bo?
                   (or (eq? (bo-step-kind step) 'expand)
                       (protoss-reaper-rush-suppressed-sym?
                        raw-sym
                        #:enemy-confirmed-air? enemy-confirmed-air-bo?
                        #:enemy-confirmed-cloak? enemy-confirmed-cloak-bo?)))
              (and defer-robo-vs-mass-reapers?
                   (memq raw-sym '(robotics-facility observer immortal warp-prism robotics-bay)))
              ;; W67-P0-1: On `PvT-ANTI-1BASE-PROXY`, still hold `[24 expand]` while an active home
              ;; breach is present (or pre-200s proxy threat without safe natural), while allowing
              ;; non-proxy in-base 2-Rax to unlock Natural promptly.
              (and (bo-playbook? next-pb)
                   (eq? (bo-playbook-id next-pb) 'PvT-ANTI-1BASE-PROXY)
                   (eq? (bo-step-kind step) 'expand)
                   (or active-base-breach?
                       (and (< frame 4480) ; pro-data: < 200.0s (4480f) hold Natural vs active home/proxy threat
                            (or real-home-threat?
                                (and (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
                                     (not (bo-eval-world-natural-safe? world)))))))
              (and contested-base-breach?
                   (not (breach-essential-sym? raw-sym)))
              (and (memq eff-forced-posture '(defend-worker-rush defend-rush))
                   (not (and (eq? race 'Terran)
                             (eq? (bo-step-kind step) 'expand)
                             (eq? (bo-step-directives-placement dirs) 'in-main-safe)
                             (>= sec 270.0) ; pro-data: >= 270.0s safe in-main 3rd CC unlock when enemy Natural is unscouted
                             (not active-base-breach?)
                             (not under-home-pressure?)
                             (not enemy-nat-pad-verified-empty?)
                             (not (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))))
                   (or (not reactive-defense-pb?)
                       (and active-base-breach?
                            (memq raw-sym '(orbital-command command-center nexus hatchery lair))))
                   (not (and (eq? (bo-step-kind step) 'train)
                             (memq raw-sym '(marine marauder hellion siege-tank zealot stalker adept immortal
                                             zergling baneling roach ravager queen
                                             raven viking-fighter cyclone observer sentry))))
                   (not (memq raw-sym
                              '(bunker shield-battery photon-cannon spine-crawler spore-crawler
                                spawning-pool roach-warren baneling-nest queen extractor
                                gateway cybernetics-core robotics-facility warp-gate-research assimilator
                                barracks barracks-techlab barracks-reactor factory factory-techlab
                                starport starport-techlab engineering-bay missile-turret
                                stimpack combat-shield concussive-shells siege-tank refinery
                                supply-depot pylon overlord))))))

        (define w-step (world-with-ledger-commits world ledger))
        (define tot-step (bo-eval-world-total-buildings w-step))
        (define units-step (bo-eval-world-live-units w-step))
        (define p-upgs-step (bo-eval-world-pending-upgrades w-step))
        ;; W61-P0-1B: `@started:<proxy-bldg>` (e.g. `tvt-proxy-2rax-reaper` Ref #2 gated on Barracks)
        ;; requires an ACTUAL placed/started structure in `fp`, never merely a walking proxy SCV.
        (define proxy-milestone-unplaced?
          (let* ([trig-ms (bo-step-trigger step)]
                 [msym (and (bo-trigger? trig-ms)
                            (eq? (bo-trigger-kind trig-ms) 'milestone-started)
                            (bo-trigger-milestone-sym trig-ms))]
                 [cm-ms (and (bo-playbook? next-pb) (bo-playbook-cheese-meta next-pb))])
            (and msym
                 (frame-perception? fp)
                 (bo-cheese-meta? cm-ms)
                 (memq msym (bo-cheese-meta-proxy-buildings cm-ms))
                 (let-values ([(hc pc) (fp-home-and-proxy-bldg-counts fp msym anchors)])
                   (= (+ hc pc) 0)))))

        (cond
          [retire-late-reaper?
           ;; Mark retired in monotonic produced table; if last frontier step, hand off immediately
           (hash-set! (macro-engine-state-produced-units st) 'reaper
                      (max 1 (hash-ref (macro-engine-state-produced-units st) 'reaper 0)))
           (if (null? (cdr steps))
               (set-macro-engine-state-bo-handoff-active?! st #t)
               (loop-steps (cdr steps) blocked-slots))]

          [(or (and (eq? raw-sym 'overlord)
                    (natural-covers-pool-defense?
                     input (bo-scout-signals-enemy-early-pool? raw-scouts)))
               skip-greedy-under-rush?
               ;; Keep training the escort while the builders scout for creep.
               ;; The live placement pass will supply a site once it sees one.
               (and (eq? raw-sym 'spine-crawler)
                    (eq? (bo-step-directives-placement dirs) 'proxy)
                    (hash? anchors)
                    (not (hash-ref anchors 'proxy-spine-xy #t)))
               skip-expand-before-core-prereqs?
               (bo-step-satisfied? step w-step))
           (when (pair? (cdr steps))
             (loop-steps (cdr steps) blocked-slots))]

          [(or proxy-milestone-unplaced?
               (not (step-ready-for-commit-or-reserve? step w-step)))
           (unless (and par? (eq? (bo-step-producer-slot step) 'worker))
             (hash-set! blocked-slots (bo-step-producer-slot step) #t))
           (when (and (pair? (cdr steps))
                      (or par?
                          (not (eq? (bo-step-producer-slot (cadr steps))
                                    (bo-step-producer-slot step)))))
             (loop-steps (cdr steps) blocked-slots))]

          [else
           (define-values (act-sym missing-chain)
             (resolve-prereq-chain raw-sym rdy tot-step units-step r-upgs p-upgs-step))
           (when (and act-sym (not (eq? act-sym raw-sym)))
             (set! repaired-rev (cons act-sym repaired-rev)))

           ;; Handle explicit Terran addon swap directive when target requires addon swap
           (define swap-dir (bo-step-directives-swap-addon dirs))
           (define pslot-sym (bo-step-producer-slot step))
           (define desired-addon-sym
             (and swap-dir (memq pslot-sym '(barracks factory starport))
                  (string->symbol (format "~a-~a" pslot-sym swap-dir))))
           (define donor-addon-ready?
             (and desired-addon-sym
                  (for/or ([df (in-list '(barracks factory starport))]
                           #:when (not (eq? df pslot-sym)))
                    (> (count-equivalent-structures rdy (string->symbol (format "~a-~a" df swap-dir))) 0))))
           (when (and desired-addon-sym
                      (= (count-equivalent-structures rdy desired-addon-sym) 0)
                      donor-addon-ready?)
             (set! swap-orders-rev
                   (cons (macro-order 'swap-addon
                                      desired-addon-sym
                                      1
                                      pslot-sym
                                      (bo-step-directives-placement dirs)
                                      #f
                                      #f
                                      'T1-core
                                      'bo-swap-addon)
                         swap-orders-rev)))

           (define eff-sym0
             (if (and desired-addon-sym (eq? act-sym desired-addon-sym) donor-addon-ready?)
                 raw-sym
                 (or act-sym raw-sym)))
           (define addon-parent-sym
             (and (eq? race 'Terran) (sc2-addon-parent-facility eff-sym0)))
           (define addon-locked?
             (and addon-parent-sym
                  (let* ([bare-slot (case addon-parent-sym
                                      [(barracks) 'barracks-naked]
                                      [(factory)  'factory-naked]
                                      [else       'starport-naked])]
                         [tl-sym    (case addon-parent-sym
                                      [(barracks) 'barracks-techlab]
                                      [(factory)  'factory-techlab]
                                      [else       'starport-techlab])]
                         [rc-sym    (case addon-parent-sym
                                      [(barracks) 'barracks-reactor]
                                      [(factory)  'factory-reactor]
                                      [else       'starport-reactor])]
                         [tot-pfac  (count-equivalent-structures tot-step addon-parent-sym)]
                         [tot-padd  (+ (count-equivalent-structures tot-step tl-sym)
                                       (count-equivalent-structures tot-step rc-sym))])
                    (and (> tot-pfac 0)
                         (<= (ledger-open-slot-count ledger bare-slot) 0)
                         (<= tot-pfac tot-padd)))))
           (define addon-parent-repair?
             (and addon-locked? (< sec 330.0))) ; pro-data: < 5:30 (330.0s) build +1 parent facility to unlock BO addon
           (when addon-parent-repair?
             (set! repaired-rev (cons addon-parent-sym repaired-rev)))
           (define eff-sym
             (if addon-parent-repair? addon-parent-sym eff-sym0))
           (define node (lookup-sc2-tech-node eff-sym))
           (cond
             ;; Past 5:30 (`>= 330.0s`), retire an addon-locked BO step so handoff is never blocked
             [(and addon-locked? (>= sec 330.0)) ; pro-data: >= 5:30 (330.0s) retire addon-locked opening step
              (if (null? (cdr steps))
                  (set-macro-engine-state-bo-handoff-active?! st #t)
                  (loop-steps (cdr steps) blocked-slots))]
             ;; Skip `starport` / non-Cyclone `factory-techlab` prereq repair while stabilizing vs 3-Rax Reaper
             [(and confirmed-terran-reaper-rush-bo?
                   (or (memq eff-sym '(starport starport-techlab starport-reactor
                                       viking-fighter viking medivac banshee liberator raven))
                       (and (eq? eff-sym 'factory-techlab) (not (eq? raw-sym 'cyclone)))))
              (when (pair? (cdr steps))
                (loop-steps (cdr steps) blocked-slots))]
             ;; Skip greedy Protoss tech/support prereq repair under >= 3 early Reapers or 3-Rax Reaper
             [(and protoss-reaper-rush-bo?
                   (protoss-reaper-rush-suppressed-sym?
                    eff-sym
                    #:enemy-confirmed-air? enemy-confirmed-air-bo?
                    #:enemy-confirmed-cloak? enemy-confirmed-cloak-bo?))
              (when (pair? (cdr steps))
                (loop-steps (cdr steps) blocked-slots))]
             ;; Skip `factory-techlab` prereq repair while stabilizing with Hellions vs >= 2 Reapers (except Cyclone)
             [(and defer-ftl-for-hellions?
                   (eq? eff-sym 'factory-techlab)
                   (not (eq? raw-sym 'cyclone)))
              (when (pair? (cdr steps))
                (loop-steps (cdr steps) blocked-slots))]
             ;; Skip repaired non-essential prereqs (e.g. `starport`) during contested base breach
             [(and contested-base-breach? (not (breach-essential-sym? eff-sym)))
              (when (pair? (cdr steps))
                (loop-steps (cdr steps) blocked-slots))]
             ;; If a prerequisite is currently under construction (`act-sym == #f`), wait cleanly
             [(or (not node) (and (not addon-parent-repair?) (not act-sym) (pair? missing-chain)))
              (when par?
                (loop-steps (cdr steps) blocked-slots))]
             [else
              (define raw-placement (bo-step-directives-placement dirs))
              ;; W61-P0-1A/1B: Cap Terran proxy Barracks at 2 when 0 home Barracks exist, and fall back
              ;; to home `'main` placement if a proxy Barracks fails to place for >= 15.0s (336f).
              (define cur-rax-tot-step (count-equivalent-structures tot-step 'barracks))
              (define proxy-rax-capped-home?
                (and (eq? race 'Terran)
                     (eq? eff-sym 'barracks)
                     (eq? raw-placement 'proxy)
                     (= home-rax-cnt-bo 0)
                     (>= (max proxy-rax-cnt-bo cur-rax-tot-step) 2))) ; pro-data: cap proxy Barracks at 2 when home has 0 Barracks
              (define proxy-rax-stalled-home?
                (and (eq? race 'Terran)
                     (eq? eff-sym 'barracks)
                     (eq? raw-placement 'proxy)
                     (not proxy-rax-capped-home?)
                     (bo-step-trigger-ready? step w-step)
                     (let ([can-try-now?
                            (or (>= (resource-ledger-avail-min ledger) (sc2-tech-node-min-cost node))
                                (refusal-active? (resource-ledger-physical-refusals ledger) 'barracks frame))]
                           [prev-w (hash-ref BO-ST-PROXY-RAX-WAIT-HT st #f)])
                       (cond
                         [(not can-try-now?)
                          (and (vector? prev-w)
                               (= cur-rax-tot-step (vector-ref prev-w 1))
                               (<= (- frame (vector-ref prev-w 2)) 224) ; physics: <= 10.0s gap keeps active stall window
                               (>= (- frame (vector-ref prev-w 0)) BO-PROXY-RAX-FALLBACK-FR))]
                         [(or (not (vector? prev-w))
                              (< frame (vector-ref prev-w 2))
                              (> cur-rax-tot-step (vector-ref prev-w 1))
                              (> (- frame (vector-ref prev-w 2)) 224)) ; physics: > 10.0s gap or new Barracks resets stall timer
                          (hash-set! BO-ST-PROXY-RAX-WAIT-HT st (vector frame cur-rax-tot-step frame))
                          #f]
                         [else
                          (vector-set! prev-w 2 frame)
                          (>= (- frame (vector-ref prev-w 0)) BO-PROXY-RAX-FALLBACK-FR)]))))
              (define-values (proxy-pow-status resolved-proxy-xy)
                (resolve-protoss-proxy-power-status race eff-sym raw-placement anchors fp sec rdy tot-step next-pb))
              (define eff-dirs
                (cond
                  [(or proxy-rax-capped-home? proxy-rax-stalled-home?
                       (and main-gateway? (eq? eff-sym 'gateway))
                       (and needs-defense-gateway? (eq? step defense-gateway) (eq? eff-sym 'gateway)))
                   (struct-copy bo-directives dirs [placement 'main])]
                  [(eq? proxy-pow-status 'fallback-home)
                   (struct-copy bo-directives dirs [placement 'auto])]
                  [(and hold-home-power? (eq? eff-sym 'pylon)
                        (eq? raw-placement 'natural-wall))
                   (struct-copy bo-directives dirs [placement 'main])]
                  [(eq? eff-sym raw-sym) (opening-directives race enemy-race next-pb step)]
                  [else dirs]))
              (hash-set! directives-ht eff-sym eff-dirs)
              (define have
                (if (and (not addon-parent-repair?) (eq? eff-sym raw-sym))
                    (step-current-have step w-step)
                    0))
              (define need-cnt (if addon-parent-repair? 1 (max 1 (- (bo-step-target-count step) have))))
              (define kind (tech-node-action-kind node))
              (define batch-cnt
                (cond
                  [addon-parent-repair? 1]
                  [(memq kind '(train morph-unit))
                   (if (eq? eff-sym 'zergling)
                       (max 1 (inexact->exact (ceiling (/ (exact->inexact need-cnt) 2.0))))
                       need-cnt)]
                  [else (if par? need-cnt 1)]))
              (define slot (resolve-producer-slot-for-node ledger eff-sym))
              (define placement (bo-step-directives-placement eff-dirs))
              (define hint-xy
                (case placement
                  [(proxy)
                   (cond
                     [(and (eq? race 'Terran) (eq? eff-sym 'bunker))
                      (resolve-terran-proxy-bunker-xy anchors)]
                     [(eq? race 'Terran)
                      (and (hash? anchors) (hash-ref anchors 'proxy #f))]
                     [else resolved-proxy-xy])]
                  [(main in-main-safe) (and (hash? anchors) (hash-ref anchors 'main #f))]
                  [(natural)           (and (hash? anchors) (hash-ref anchors 'natural #f))]
                  [(natural-wall)      (and (hash? anchors)
                                            (or (hash-ref anchors 'wall #f)
                                                (hash-ref anchors 'natural #f)))]
                  [(third)             (and (hash? anchors) (hash-ref anchors 'third #f))]
                  [else #f]))
              (define tier
                (if (memq eff-forced-posture '(defend-worker-rush defend-rush))
                    'T0-survival
                    'T1-core))
              (define req
                (ledger-request eff-sym
                                'bo
                                tier
                                kind
                                (* batch-cnt (sc2-tech-node-min-cost node))
                                (* batch-cnt (sc2-tech-node-gas-cost node))
                                (* batch-cnt (sc2-tech-node-supply-cost node))
                                slot
                                (tech-node-slot-duration-sec node)
                                batch-cnt
                                hint-xy
                                (cond
                                  [addon-parent-repair? 'bo-addon-lock-parent-repair]
                                  [(eq? eff-sym raw-sym) 'bo-step]
                                  [else 'bo-prereq-repair])))

              (when (and (eq? proxy-pow-status 'need-proxy-pylon)
                         resolved-proxy-xy
                         (not (ormap (lambda (cr) (eq? (ledger-request-id cr) 'pylon))
                                     (ledger-committed-requests ledger))))
                (define pnode-rep (lookup-sc2-tech-node 'pylon))
                (when pnode-rep
                  (hash-set! directives-ht 'pylon (bo-directives #f 0 #f 'proxy #f #f))
                  (define preq-rep
                    (ledger-request 'pylon 'bo 'T1-core 'build
                                    (sc2-tech-node-min-cost pnode-rep)
                                    (sc2-tech-node-gas-cost pnode-rep)
                                    0 'worker (tech-node-slot-duration-sec pnode-rep)
                                    1 resolved-proxy-xy 'bo-proxy-pylon-repair))
                  (unless (ledger-try-commit! ledger preq-rep)
                    (ledger-reserve! ledger preq-rep))))

              (define slot-already-blocked? (hash-ref blocked-slots slot #f))
              (define committed
                (and (not slot-already-blocked?)
                     (not (memq proxy-pow-status '(wait-warping need-proxy-pylon)))
                     (bo-step-trigger-ready? step w-step)
                     (ledger-try-commit! ledger req)))
              ;; G*=0 gas-deadlock guard: never reserve mineral/gas escrow for a step needing
              ;; more vespene than `avail-gas` when 0 gas harvesters are active!
              (define gas-deadlocked-step?
                (and (> (sc2-tech-node-gas-cost node) (resource-ledger-avail-gas ledger))
                     no-active-gas-harvesters?))
              ;; Contested-breach Bunker escrow guard (`#15`): commit `bunker` when `>= 100M`
              ;; is available right now, but skip `ledger-reserve!` when `< 150M` is available
              ;; and open `barracks`/`factory` slots can immediately train active defenders!
              (define open-defender-prod-slots?
                (or (> (+ (ledger-open-slot-count ledger 'barracks)
                          (ledger-open-slot-count ledger 'barracks-naked)
                          (ledger-open-slot-count ledger 'barracks-reactor)
                          (ledger-open-slot-count ledger 'barracks-techlab)
                          (ledger-open-slot-count ledger 'factory)
                          (ledger-open-slot-count ledger 'factory-naked)
                          (ledger-open-slot-count ledger 'factory-reactor)
                          (ledger-open-slot-count ledger 'factory-techlab))
                       0)
                    (ormap (lambda (r) (memq (ledger-request-id r) '(marine marauder hellion)))
                           (ledger-committed-requests ledger))))
              (define bunker-breach-skip-reserve?
                (and contested-base-breach?
                     (eq? eff-sym 'bunker)
                     (< (resource-ledger-avail-min ledger) 150) ; physics: < 150M leaves < 50M for Marine after 100M Bunker escrow
                     open-defender-prod-slots?))

              (cond
                [committed
                 (when (pair? (cdr steps))
                   (loop-steps (cdr steps) blocked-slots))]
                [(or gas-deadlocked-step? bunker-breach-skip-reserve?)
                 (when (pair? (cdr steps))
                   (loop-steps (cdr steps) blocked-slots))]
                [else
                 ;; A third Hatchery can lock minerals while larvae accumulate.
                 ;; Count live Drones, eggs and commitments, keeping the existing
                 ;; two-worker-cost sprint and a deadline even if workers die.
                 ;; Pro sample: 209 Hatch-first games with a third by 4:00.
                 (when (and (eq? race 'Zerg)
                            (eq? (bo-step-kind step) 'expand)
                            (eq? eff-sym 'hatchery)
                            (not slot-already-blocked?)
                            (eq? (bo-playbook-archetype next-pb) 'macro-3base)
                            (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
                            (not cheese-followup-active?)
                            (not reactive-defense-pb?)
                            (not real-home-threat?)
                            (zero? home-val-34) ; Leave larvae for combat even during a lone Reaper raid.
                            (not (memq eff-forced-posture '(defend-worker-rush defend-rush)))
                            (= (bo-eval-world-total-bases w-step) 2)
                            (= (bo-eval-world-ready-bases w-step) 2)
                            (< frame (SC2-SECONDS->FRAMES 164.0)) ; pro-data: upper quartile third start 163.5s
                            (< (ht-int units-step 'drone) 23) ; pro-data: median 23 Drones at third start
                            (positive? (ledger-open-slot-count ledger 'larva)))
                   (define drone (lookup-sc2-tech-node 'drone))
                   (define cost (sc2-tech-node-min-cost drone))
                   (define bank (resource-ledger-avail-min ledger))
                   (when (> (- (ledger-request-min-cost req) bank) (* 2 cost))
                     (ledger-try-commit!
                      ledger
                      (ledger-request 'drone 'bo 'T1-core 'train cost 0
                                      (sc2-tech-node-supply-cost drone)
                                      'larva (tech-node-slot-duration-sec drone)
                                      1 #f 'bo-opening-worker-continuity))))
                 ;; W56-P0-3: Opening Disjoint TownHall Worker Continuity (Protoss/Terran):
                 ;; Never allow a non-cheese macro BO structure/expand/tech reservation to starve
                 ;; idle TownHalls of continuous 50M Probe/SCV training on >= 2 bases or gas-gated
                 ;; steps, while preserving exact combat-train cycles and final mineral sprints!
                 (when (and (memq race '(Protoss Terran))
                            (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
                            (not (memq eff-forced-posture '(defend-worker-rush defend-rush)))
                            (not contested-base-breach?)
                            (not (memq (bo-playbook-archetype next-pb)
                                       '(reactive-defense anti-rush defend-rush defensive-anti-allin)))
                            (not (eq? (bo-step-kind step) 'train))
                            (not (eq? eff-sym 'orbital-command))
                            (not (and (memq eff-sym '(pylon supply-depot))
                                      (<= (resource-ledger-avail-supply ledger) 2)))) ; physics: <= 2 free supply prioritizes supply provider
                   (define w-sym-bo (race-worker-sym race))
                   (define w-node-bo (lookup-sc2-tech-node w-sym-bo))
                   (when w-node-bo
                     (define w-cost-bo (max 1 (sc2-tech-node-min-cost w-node-bo)))
                     (define avail-m-bo (resource-ledger-avail-min ledger))
                     (define avail-g-bo (resource-ledger-avail-gas ledger))
                     (define avail-s-bo (resource-ledger-avail-supply ledger))
                     (define miss-m-bo (max 0 (- (ledger-request-min-cost req) avail-m-bo)))
                     (define miss-g-bo (max 0 (- (ledger-request-gas-cost req) avail-g-bo)))
                     (define tot-b-bo (max 1 (bo-eval-world-total-bases w-step)))
                     (define cur-w-bo
                       (+ (bo-eval-world-workers w-step)
                          (for/sum ([cr (in-list (ledger-committed-requests ledger))]
                                    #:when (eq? (ledger-request-id cr) w-sym-bo))
                            (ledger-request-count cr))))
                     (define g-sym-bo (if (eq? race 'Protoss) 'assimilator 'refinery))
                     (define tot-g-bo (max 1 (count-equivalent-structures tot-step g-sym-bo)))
                     (define sat-ceil-bo
                       (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE tot-b-bo)
                          (* SC2-IDEAL-WORKERS-PER-GEYSER tot-g-bo))) ; physics: 16 mineral/base + 3 gas/geyser
                     (define open-th-bo (ledger-open-slot-count ledger 'townhall-any))
                     (define open-bare-bo (ledger-open-slot-count ledger 'townhall-bare))
                     (define hold-oc-bare-bo?
                       (and (eq? race 'Terran)
                            (> open-bare-bo 0)
                            (> (count-equivalent-structures rdy 'barracks) 0)
                            (< (count-equivalent-structures tot-step 'orbital-command)
                               (count-equivalent-structures rdy 'command-center))
                            (>= avail-m-bo 100))) ; physics: >= 100M preserves bare CC slot for 150M Orbital Command
                     (define usable-th-bo
                       (if hold-oc-bare-bo?
                           (max 0 (- open-th-bo open-bare-bo))
                           open-th-bo))
                     (define expand-sprint-bo?
                       (and (eq? (bo-step-kind step) 'expand)
                            (or (<= miss-m-bo (* 2 w-cost-bo)) ; physics: <= 100M away from 400M/300M TownHall finishes expand sprint
                                (and (>= avail-m-bo 250) ; physics: >= 250M is within ~6-8s of 400M Natural/3rd TownHall
                                     (or (>= tot-b-bo 2)
                                         (eq? race 'Terran)
                                         (>= cur-w-bo (+ SC2-IDEAL-WORKERS-PER-MINERAL-LINE SC2-IDEAL-WORKERS-PER-GEYSER))))))) ; physics: 19-Probe 1-base saturation sprint
                     (define mineral-bldg-sprint-bo?
                       (and (not (eq? (bo-step-kind step) 'expand))
                            (<= miss-g-bo 0)
                            (<= miss-m-bo (* 2 w-cost-bo)))) ; physics: <= 100M away from mineral-ready BO structure
                     (define allow-w-bo?
                       (and (> usable-th-bo 0)
                            (< cur-w-bo sat-ceil-bo)
                            (>= avail-m-bo w-cost-bo)
                            (>= avail-s-bo 1)
                            (not expand-sprint-bo?)
                            (not mineral-bldg-sprint-bo?)))
                     (when allow-w-bo?
                       (define w-batch-bo
                         (min usable-th-bo
                              (quotient avail-m-bo w-cost-bo)
                              avail-s-bo
                              (max 0 (- sat-ceil-bo cur-w-bo))))
                       (when (> w-batch-bo 0)
                         (ledger-try-commit!
                          ledger
                          (ledger-request w-sym-bo
                                          'bo
                                          'T1-core
                                          'train
                                          (* w-batch-bo w-cost-bo)
                                          0
                                          (* w-batch-bo (sc2-tech-node-supply-cost w-node-bo))
                                          'townhall-any
                                          (tech-node-slot-duration-sec w-node-bo)
                                          w-batch-bo
                                          #f
                                          'bo-opening-worker-continuity))))))
                 (ledger-reserve! ledger req)
                 (unless (eq? slot 'worker)
                   (hash-set! blocked-slots slot #t))
                 ;; W60-P0-3A: Never let a pending non-cheese Natural Expand (`total-bases == 1`)
                 ;; be starved by later non-survival disjoint-slot BO tech/gas steps; only allow
                 ;; supply providers (`supply-depot`/`pylon`/`overlord`) or `orbital-command` past it.
                 (define hold-nat-expand-escrow?
                   (and (eq? (bo-step-kind step) 'expand)
                        (= (bo-eval-world-total-bases w-step) 1) ; physics: 1-base Natural expansion priority
                        (not (bo-cheese-meta? (bo-playbook-cheese-meta next-pb)))
                        (not (memq eff-forced-posture '(defend-worker-rush defend-rush)))
                        (not contested-base-breach?)))
                 ;; Advance to subsequent step if `parallel?` OR if next step uses a disjoint slot
                 (when (pair? (cdr steps))
                   (define next-steps
                     (if hold-nat-expand-escrow?
                         (filter (lambda (s)
                                   (memq (bo-step-target-sym s)
                                         '(supply-depot pylon overlord orbital-command)))
                                 (cdr steps))
                         (cdr steps)))
                   (when (pair? next-steps)
                     (define next-step (car next-steps))
                     (define next-slot (resolve-producer-slot-for-node ledger (bo-step-target-sym next-step)))
                     (when (or par? (not (eq? next-slot slot)))
                       (loop-steps next-steps blocked-slots))))])])]))))

  (define final-handoff? (macro-engine-state-bo-handoff-active? st))
  (define final-front
    (if (and final-handoff? (not eff-handoff?))
        (bo-front-result next-pb
                         (bo-front-result-branched-reason front)
                         #t
                         eff-forced-posture
                         '()
                         0
                         (bo-front-result-energy-hints front)
                         (bo-front-result-handoff front))
        front))

  ;; The opening may hand off with a ready Factory and no Tank. Establish
  ;; the planned siege position before workers and secondary add-ons take
  ;; the bank. Once the third is online, leave army priorities to the
  ;; composition solver so a deferred Tank cannot displace late counters.
  (when (and (eq? race 'Terran)
             final-handoff?
             (bo-handoff-spec? eff-handoff-spec)
             (positive? (hash-ref (bo-handoff-spec-base-comp eff-handoff-spec) 'siege-tank 0))
             (not (or reaper-response enemy-confirmed-air-bo? enemy-confirmed-cloak-bo?
                      under-home-pressure?))
             (not (memq eff-forced-posture '(cheese-commit defend-worker-rush defend-rush)))
             (= (bo-eval-world-ready-bases world) 2) ; pro-data: two-base bio transition
             (>= live-marines-bo TERRAN-REAPER-STAB-MARINES)
             (or (eq? enemy-race 'Terran)
                 (and (eq? enemy-race 'Protoss)
                      (positive? (count-equivalent-units (bo-eval-world-live-units world) 'medivac))))
             (zero? (count-equivalent-units (bo-eval-world-produced-units world) 'siege-tank))
             (zero? (ledger-committed-unit-count ledger 'siege-tank))
             (positive? (ledger-open-slot-count ledger 'factory-techlab))
             (not (slot-has-active-reservation? ledger 'factory-techlab))
             (tech-prereqs-ready? 'siege-tank (bo-eval-world-ready-buildings world)
                                  (bo-eval-world-live-units world) (bo-eval-world-researched-upgrades world)))
    (define tank (lookup-sc2-tech-node 'siege-tank))
    (define cost (sc2-tech-node-min-cost tank))
    (define gas (sc2-tech-node-gas-cost tank))
    (define supply (sc2-tech-node-supply-cost tank))
    (when (and (>= (resource-ledger-avail-gas ledger) gas)
               (>= (resource-ledger-avail-supply ledger) supply)
               (>= (resource-ledger-avail-min ledger)
                   (- cost (sc2-tech-node-min-cost (lookup-sc2-tech-node 'scv)))))
      (define req
        (ledger-request 'siege-tank 'bo 'T1-core 'train cost gas supply 'factory-techlab
                        (tech-node-slot-duration-sec tank) 1 #f 'first-siege-tank))
      (unless (ledger-try-commit! ledger req)
        (ledger-reserve! ledger req))))

  (bo-exec-outcome
   final-front
   (for/hasheq ([(k v) (in-hash directives-ht)]) (values k v))
   (reverse swap-orders-rev)
   (remove-duplicates (reverse repaired-rev))))
