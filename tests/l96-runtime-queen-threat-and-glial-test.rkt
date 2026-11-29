#lang racket/base

;; =============================================================================
;; `tests/l96-runtime-queen-threat-and-glial-test.rkt`
;; Verification Suite for Runtime Armed-Enemy Separation, Brain-to-Actuator
;; Upgrade/Tech Contract, and Contested-Natural Safe Main-Interior Placement:
;;   Group 1 (T1a-T1g): Asymmetric ally-support vs armed-enemy threat separation
;;                      (`enemy-combat-unit-excluded-sym?`, `0.0` supply for <=2
;;                      distant macro Queens, `36.0` for 20 distant Queens, `8.0`
;;                      for 4 close Queens, local supply/rush, posture/Lanchester).
;;   Group 2 (T2a-T2g): Universal `l2-brain-authorized-research-or-tech?` contract
;;                      (`glial-reconstitution`, `centrifical-hooks`, `baneling-nest`,
;;                      `grooved-spines`, `blink`, plus AA Spire gas guard).
;;   Group 3 (T3a-T3g): Generalized Protoss contested-natural safe Main-interior
;;                      tech placement (`cybernetics-core`, `robotics-facility`,
;;                      `twilight-council`, `stargate`, `forge`, `gateway`, and
;;                      in-main emergency Pylon while preserving peaceful walling).
;; =============================================================================

(require racket/list
         racket/math
         "../lib/bot-runtime.rkt")

(define pass-count 0)
(define fail-count 0)

(define (check-test name pred [detail ""])
  (if pred
      (begin
        (set! pass-count (add1 pass-count))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! fail-count (add1 fail-count))
        (printf "  [FAIL] ~a :: ~a\n" name detail))))

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:shield [sh 0.0]
              #:bp [bp 1.0]
              #:oc [oc 0]
              #:flying [fly? #f]
              #:hallucination? [hall? #f]
              #:ah [ah #f]
              #:ih [ih #f]
              #:vc [vc #f])
  (define h0
    (hash 'id id 'type sym 'x x 'y y 'z 10.0
          'hp hp 'max-hp hp 'shield sh 'max-shield sh 'shields sh 'max-shields sh
          'build-progress bp 'order-count oc 'order-ability-id 0
          'display-type 1 'snapshot? #f 'flying fly? 'flying? fly? 'is-flying fly? 'powered? #t
          'busy? (> oc 0) 'is-hallucination hall?))
  (define h1 (if ah (hash-set h0 'assigned-harvesters ah) h0))
  (define h2 (if ih (hash-set h1 'ideal-harvesters ih) h1))
  (if vc (hash-set h2 'vespene-contents vc) h2))

(define (mk-workers sym n id0 bx by)
  (for/list ([i (in-range n)])
    (mk-u (+ id0 i) sym
          (+ bx -3.0 (* 0.3 (modulo i 8)))
          (+ by -2.0 (* 0.3 (quotient i 8)))
          #:hp (case sym [(scv) 45.0] [(drone) 40.0] [else 20.0])
          #:shield (if (eq? sym 'probe) 20.0 0.0))))

(define (mk-min-patches bx by id0)
  (for/list ([i (in-range 8)])
    (hash 'id (+ id0 i) 'type 'mineral-field
          'x (- bx 5.5) 'y (+ by (- (* i 1.0) 3.5))
          'minerals 1500 'mineral-contents 1500)))

(define (mk-live-obs #:race race
                     #:enemy-race enemy-race
                     #:frame frame
                     #:minerals [minerals 300]
                     #:gas [gas 200]
                     #:supply-used [sup-used 44]
                     #:supply-cap [sup-cap 66]
                     #:army-supply [army-sup 12]
                     #:mharv [mharv 24]
                     #:vharv [vharv 6]
                     #:bx [bx 28.0] #:by [by 28.0]
                     #:nx [nx 56.0] #:ny [ny 32.0]
                     #:au [au '()] #:ab [ab '()]
                     #:eu [eu '()] #:eb [eb '()]
                     #:researched [researched '()]
                     #:extra [extra (hasheq)])
  (define base
    (hash 'frame frame 'race race 'enemy-race enemy-race
          'opponent-requested-race enemy-race
          'minerals minerals 'gas gas
          'supply-used sup-used 'supply-cap sup-cap
          'supply-left (max 0 (- sup-cap sup-used))
          'army-supply army-sup
          'mineral-harvesters mharv 'gas-harvesters vharv 'vespene-harvesters vharv
          'base-x bx 'base-y by
          'natural-x nx 'natural-y ny 'nat-x nx 'nat-y ny
          'third-x 76.0 'third-y 36.0
          'enemy-x 160.0 'enemy-y 160.0
          'enemy-natural-x 138.0 'enemy-natural-y 142.0
          'enemy-expand-x 138.0 'enemy-expand-y 142.0
          'map-width 200.0 'map-height 200.0
          'ally-units au 'ally-buildings ab
          'enemy-units eu 'enemy-buildings eb
          'researched-upgrades researched
          'mineral-patches (mk-min-patches bx by 9100)
          'vespene-geysers (list (hash 'id 9201 'x (+ bx 4.0) 'y (+ by 4.0) 'gas 2250))))
  (for/fold ([h base]) ([(k v) (in-hash extra)])
    (hash-set h k v)))

(define (has-research? acts upg-sym)
  (ormap (lambda (a) (and (pair? a) (eq? (car a) 'research) (eq? (second a) upg-sym))) acts))

(define (find-build acts bldg-sym)
  (findf (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) bldg-sym))) acts))

(define (step-with-brain-auth! rt obs #:scheduled [sids '()] #:saving-for [sf 'none])
  (define f0 (hash-ref obs 'frame 4000))
  (define m0 (hash-ref obs 'minerals 0))
  (define g0 (hash-ref obs 'gas 0))
  (void (step-layer2-economy! rt (hash-set* obs 'minerals 0 'gas 0)))
  (define mb-pair (unbox (rt-macro-bundle-cache rt)))
  (define cv (and (pair? mb-pair) (cdr mb-pair)))
  (cond
    [(not (and (vector? cv) (macro-brain-decision? (vector-ref cv 2))))
     (step-layer2-economy! rt (hash-set obs 'frame (add1 f0)))]
    [else
     (define md0 (vector-ref cv 2))
     (define merged-sids (remove-duplicates (append sids (macro-brain-decision-scheduled-ids md0)) eq?))
     (define md1
       (struct-copy macro-brain-decision md0
                    [scheduled-ids merged-sids]
                    [saving-for (if (eq? sf 'keep) (macro-brain-decision-saving-for md0) sf)]
                    [reserved-min-floor 0]
                    [reserved-gas-floor 0]))
     (vector-set! cv 2 md1)
     (vector-set! cv 8 (quotient (min (max m0 0) 800) 25))
     (vector-set! cv 9 (quotient (min (max g0 0) 600) 25))
     (define fp-sig (hash-ref (rt-wall-state rt) 'l89-fp-cache-sig #f))
     (when (and (vector? fp-sig) (>= (vector-length fp-sig) 3))
       (vector-set! fp-sig 1 (quotient m0 25))
       (vector-set! fp-sig 2 (quotient g0 25)))
     (step-layer2-economy! rt (hash-set obs 'frame (add1 f0)))]))

(define (seed-natural-choke-wall! rt obs
                                  #:pylon [pylon '(57.0 . 37.0)]
                                  #:slot-1 [slot-1 '(61.5 . 40.5)]
                                  #:slot-2 [slot-2 '(57.5 . 43.3)]
                                  #:slot-3 [slot-3 '(53.5 . 41.5)])
  (define wall-st (rt-wall-state rt))
  (define bx (hash-ref obs 'base-x 28.0))
  (define by (hash-ref obs 'base-y 28.0))
  (define nx (hash-ref obs 'nat-x 56.0))
  (define ny (hash-ref obs 'nat-y 32.0))
  (define er (hash-ref obs 'enemy-race 'Terran))
  (define ex (hash-ref obs 'enemy-x 160.0))
  (define ey (hash-ref obs 'enemy-y 160.0))
  (define pkey (list bx by nx ny er er #f ex ey (eq-hash-code #f)))
  (define wall-ht
    (hash 'locus 'natural-choke 'sealed? #t
          'pylon pylon 'slot-1 slot-1 'slot-2 slot-2 'slot-3 slot-3
          'door '(59.5 . 42.0) 'door-park '(58.5 . 41.0)))
  (hash-set! wall-st 'cached-protoss-wall (cons pkey wall-ht))
  wall-ht)

(printf "=== Runtime Armed-Enemy Queen Threat, Brain-Actuator Contract & Safe Main Tech Suite ===\n")

;; =============================================================================
;; Group 1: Law 1 -- Asymmetric Armed-Enemy Threat vs Ally Support Separation
;; =============================================================================
(let ()
  (define q-ally (mk-u 101 'queen 30.0 30.0 #:hp 175.0))
  (define q-enemy (mk-u 201 'queen 52.0 34.0 #:hp 175.0))
  (define qb-enemy (mk-u 202 'queen-burrowed 52.0 35.0 #:hp 175.0))
  (define q-hall (mk-u 203 'queen 52.0 36.0 #:hp 175.0 #:hallucination? #t))

  ;; T1a: Ally Queen excluded from offensive squad draft, Enemy Queen included in threat!
  (check-test "T1a-ally-queen-excluded-but-enemy-queen-included-as-combat-threat"
              (and (not (combat-unit-record? q-ally))
                   (combat-unit-record? q-enemy #t)
                   (combat-unit-record? qb-enemy #t)
                   (not (combat-unit-record? q-hall #t))
                   (not (enemy-combat-unit-excluded-sym? 'queen))
                   (not (enemy-combat-unit-excluded-sym? 'queen-burrowed))
                   (enemy-combat-unit-excluded-sym? 'drone)
                   (enemy-combat-unit-excluded-sym? 'overlord))
              "ally/enemy queen exclusion mismatch")

  ;; T1b: 2 distant peaceful enemy Queens at (150, 150) -> 0.0 vis-enemy-army-sup (0.0% opening drift!)
  (define rt-z1 (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define obs-2dist
    (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 3360
                 #:eu (for/list ([i (in-range 2)])
                        (mk-u (+ 300 i) 'queen (+ 150.0 i) 150.0 #:hp 175.0))))
  (define-values (vis-2d est-2d _w2d _th2d)
    (l1b-enemy-army-supply-and-workers obs-2dist rt-z1 3360))
  (check-test "T1b-2-distant-enemy-queens-yield-0.0-vis-enemy-army-sup"
              (and (= vis-2d 0.0) (= est-2d 0.0))
              (format "vis=~a est=~a" vis-2d est-2d))

  ;; T1c: 20 distant enemy Queens -> 36.0 vis-enemy-army-sup; 64 distant Queens -> 124.0!
  (define rt-z2 (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define obs-20dist
    (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 6000
                 #:eu (for/list ([i (in-range 20)])
                        (mk-u (+ 400 i) 'queen (+ 140.0 (* 0.5 i)) 145.0 #:hp 175.0))))
  (define-values (vis-20d est-20d _w20d _th20d)
    (l1b-enemy-army-supply-and-workers obs-20dist rt-z2 6000))
  (define rt-z3 (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define obs-64dist
    (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 9000
                 #:eu (for/list ([i (in-range 64)])
                        (mk-u (+ 500 i) 'queen (+ 130.0 (* 0.3 i)) 140.0 #:hp 175.0))))
  (define-values (vis-64d _est64 _w64 _th64)
    (l1b-enemy-army-supply-and-workers obs-64dist rt-z3 9000))
  (check-test "T1c-20-distant-queens-yield-36.0-and-64-distant-queens-yield-124.0"
              (and (= vis-20d 36.0) (= est-20d 36.0) (= vis-64d 124.0))
              (format "vis20=~a est20=~a vis64=~a" vis-20d est-20d vis-64d))

  ;; T1d: 4 close enemy Queens (<= 44.0t of home/natural) -> 8.0 vis-enemy-army-sup (100% counted!)
  (define rt-z4 (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define four-close-queens
    (for/list ([i (in-range 4)])
      (mk-u (+ 600 i) 'queen (+ 62.0 (* 1.0 i)) 34.0 #:hp 175.0)))
  (define obs-4close
    (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 4500 #:eu four-close-queens))
  (define-values (vis-4c est-4c _w4c _th4c)
    (l1b-enemy-army-supply-and-workers obs-4close rt-z4 4500))
  (check-test "T1d-4-close-enemy-queens-yield-8.0-vis-enemy-army-sup"
              (and (= vis-4c 8.0) (= est-4c 8.0))
              (format "vis4c=~a est4c=~a" vis-4c est-4c))

  ;; T1e: Mixed 2 close Queens + 5 distant Queens + 3 hallucinated Queens -> 4.0 + 6.0 + 0.0 = 10.0
  (define rt-z5 (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define obs-mixed-q
    (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 5000
                 #:eu (append (for/list ([i (in-range 2)])
                                (mk-u (+ 700 i) 'queen (+ 58.0 i) 33.0 #:hp 175.0))
                              (for/list ([i (in-range 5)])
                                (mk-u (+ 710 i) 'queen-burrowed (+ 150.0 i) 150.0 #:hp 175.0))
                              (for/list ([i (in-range 3)])
                                (mk-u (+ 720 i) 'queen (+ 50.0 i) 32.0 #:hp 175.0 #:hallucination? #t)))))
  (define-values (vis-mix _est-mix _wmix _thmix)
    (l1b-enemy-army-supply-and-workers obs-mixed-q rt-z5 5000))
  (check-test "T1e-mixed-close-distant-and-hallucinated-queens-accounting"
              (= vis-mix 10.0)
              (format "vis-mix=~a" vis-mix))

  ;; T1f: Local l2-combat-supply-within? (enemy?=#t) & filter-rush-threat-enemies include enemy Queens!
  (define local-q-sup
    (l2-combat-supply-within? (cons q-hall four-close-queens) 62.0 34.0 15.0 #t))
  (define rush-q-list
    (filter-rush-threat-enemies (cons q-hall four-close-queens) 28.0 28.0 56.0 32.0))
  (check-test "T1f-local-combat-supply-within-and-rush-filter-include-enemy-queens"
              (and (= local-q-sup 8.0) (= (length rush-q-list) 4))
              (format "local-sup=~a rush-len=~a" local-q-sup (length rush-q-list)))

  ;; T1g: Posture & Lanchester integration vs 40 distant Queens (76.0 supply): blocks premature *Victory!
  (define rt-post (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg #:initial-posture 'MutaLurkerContain))
  (define z-army-32
    (append (mk-workers 'drone 44 800 28.0 28.0)
            (for/list ([i (in-range 16)])
              (mk-u (+ 900 i) 'roach (+ 54.0 (* 0.4 i)) 34.0 #:hp 145.0))))
  (define q40-distant
    (for/list ([i (in-range 40)])
      (mk-u (+ 1000 i) 'queen (+ 142.0 (* 0.3 i)) 142.0 #:hp 175.0)))
  (define obs-q40
    (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 6000
                 #:supply-used 76 #:supply-cap 100 #:army-supply 32 #:mharv 38 #:vharv 6
                 #:au z-army-32
                 #:ab (list (mk-u 880 'lair 28.0 28.0 #:hp 2000.0)
                            (mk-u 881 'hatchery 56.0 32.0 #:hp 1500.0))
                 #:eu q40-distant
                 #:extra (hasheq 'fap-score 20.0)))
  (define next-p-from-contain (compute-next-posture rt-post obs-q40 20.0))
  (define rt-post-vic (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg #:initial-posture 'SwarmVictory))
  (define next-p-from-vic (compute-next-posture rt-post-vic obs-q40 20.0))
  (define step-res-q40 (step-live-bot-runtime! rt-post obs-q40))
  (check-test "T1g-mass-enemy-queens-block-premature-victory-and-trigger-pullback"
              (and (not (eq? next-p-from-contain 'SwarmVictory))
                   (eq? next-p-from-vic 'MacroHydraLurker)
                   (hash? step-res-q40))
              (format "from-contain=~a from-vic=~a" next-p-from-contain next-p-from-vic)))

;; =============================================================================
;; Group 2: Law 2 -- Universal L2 Brain-to-Actuator Upgrade & Tech Contract
;; =============================================================================
(let ()
  (define z-base-bldgs
    (list (mk-u 2001 'lair 28.0 28.0 #:hp 2000.0)
          (mk-u 2002 'hatchery 56.0 32.0 #:hp 1500.0)
          (mk-u 2003 'spawning-pool 31.0 25.0 #:hp 1000.0)
          (mk-u 2004 'roach-warren 33.0 25.0 #:hp 850.0)
          (mk-u 2005 'baneling-nest 25.0 31.0 #:hp 850.0)
          (mk-u 2006 'hydralisk-den 25.0 25.0 #:hp 850.0)
          (mk-u 2007 'extractor 32.0 32.0 #:hp 500.0 #:ah 3 #:ih 3 #:vc 1800)
          (mk-u 2008 'extractor 24.0 32.0 #:hp 500.0 #:ah 3 #:ih 3 #:vc 1800)))
  (define z-def-units
    (append (mk-workers 'drone 36 2100 28.0 28.0)
            (list (mk-u 2190 'overlord 28.0 28.0 #:hp 200.0 #:flying #t)
                  (mk-u 2191 'queen 29.0 29.0 #:hp 175.0)
                  (mk-u 2192 'queen 55.0 32.0 #:hp 175.0))
            (for/list ([i (in-range 5)])
              (mk-u (+ 2200 i) 'roach (+ 52.0 (* 0.5 i)) 32.0 #:hp 145.0))))
  (define attacking-marines-14
    (for/list ([i (in-range 14)])
      (mk-u (+ 2500 i) 'marine (+ 60.0 (* 0.4 (modulo i 5))) (+ 31.0 (* 0.4 (quotient i 5))) #:hp 45.0)))

  ;; T2a: Brain-scheduled `glial-reconstitution` under active base attack emits immediately!
  (define rt-2a (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define obs-2a
    (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 6000
                 #:minerals 460 #:gas 150 #:supply-used 52 #:supply-cap 76 #:army-supply 10
                 #:mharv 30 #:vharv 6 #:au z-def-units #:ab z-base-bldgs #:eu attacking-marines-14
                 #:researched '(metabolic-boost)))
  (define acts-2a
    (step-with-brain-auth! rt-2a obs-2a #:scheduled '(glial-reconstitution)))
  (check-test "T2a-brain-scheduled-glial-reconstitution-fires-under-base-attack"
              (has-research? acts-2a 'glial-reconstitution)
              (format "acts=~s" acts-2a))

  ;; T2b: Brain `saving-for = 'glial-reconstitution` at 120M/110G (<800M crisis deferral!) unlocks research!
  (define rt-2b (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define obs-2b
    (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 6050
                 #:minerals 130 #:gas 115 #:supply-used 52 #:supply-cap 76 #:army-supply 10
                 #:mharv 30 #:vharv 6 #:au z-def-units #:ab z-base-bldgs #:eu attacking-marines-14
                 #:researched '(metabolic-boost)))
  (define acts-2b
    (step-with-brain-auth! rt-2b obs-2b #:saving-for 'glial-reconstitution))
  (check-test "T2b-brain-saving-for-glial-reconstitution-clears-escrow-under-crisis"
              (has-research? acts-2b 'glial-reconstitution)
              (format "acts=~s" acts-2b))

  ;; T2c: Brain-scheduled `centrifical-hooks` under attack vs 14 Marines (0 Banelings) fires!
  (define rt-2c (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define obs-2c
    (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 6200
                 #:minerals 260 #:gas 180 #:supply-used 52 #:supply-cap 76 #:army-supply 10
                 #:mharv 30 #:vharv 6 #:au z-def-units #:ab z-base-bldgs #:eu attacking-marines-14
                 #:researched '(metabolic-boost glial-reconstitution)))
  (define acts-2c
    (step-with-brain-auth! rt-2c obs-2c #:scheduled '(centrifical-hooks)))
  (check-test "T2c-brain-scheduled-centrifical-hooks-fires-under-attack-and-vs-14-marines"
              (has-research? acts-2c 'centrifical-hooks)
              (format "acts=~s" acts-2c))

  ;; T2d: >= 10 Zerglings (0 Banelings) vs 14 distant Marines unlocks `centrifical-hooks` cleanly!
  (define rt-2d (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define z-ling-units
    (append z-def-units
            (for/list ([i (in-range 12)])
              (mk-u (+ 2300 i) 'zergling (+ 50.0 (* 0.3 i)) 34.0 #:hp 35.0))))
  (define distant-marines-14
    (for/list ([i (in-range 14)])
      (mk-u (+ 2600 i) 'marine (+ 130.0 (* 0.4 i)) 130.0 #:hp 45.0)))
  (define z-3base-bldgs
    (cons (mk-u 2009 'hatchery 76.0 36.0 #:hp 1500.0) z-base-bldgs))
  (define obs-2d
    (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 6400
                 #:minerals 420 #:gas 400 #:supply-used 62 #:supply-cap 92 #:army-supply 26
                 #:mharv 30 #:vharv 6 #:au z-ling-units #:ab z-3base-bldgs #:eu distant-marines-14
                 #:researched '(metabolic-boost glial-reconstitution burrow)))
  (define acts-2d (step-layer2-economy! rt-2d obs-2d))
  (check-test "T2d-10plus-zerglings-unlock-centrifical-hooks-despite-14-enemy-marines"
              (has-research? acts-2d 'centrifical-hooks)
              (format "acts=~s" acts-2d))

  ;; T2e: Brain-scheduled `baneling-nest` on 2 Hatcheries + Roach Warren under base attack builds!
  (define rt-2e (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define z-bldgs-no-bn
    (filter (lambda (b) (not (eq? (hash-ref b 'type #f) 'baneling-nest))) z-base-bldgs))
  (define obs-2e
    (mk-live-obs #:race 'Zerg #:enemy-race 'Protoss #:frame 4800
                 #:minerals 260 #:gas 120 #:supply-used 48 #:supply-cap 66 #:army-supply 10
                 #:mharv 30 #:vharv 6 #:au z-def-units #:ab z-bldgs-no-bn
                 #:eu (for/list ([i (in-range 6)])
                        (mk-u (+ 2700 i) 'zealot (+ 60.0 (* 0.5 i)) 33.0 #:hp 100.0 #:shield 50.0))
                 #:researched '(metabolic-boost)
                 #:extra (hasheq 'creep-Anchors (list (cons 31.0 26.0)))))
  (define acts-2e
    (step-with-brain-auth! rt-2e obs-2e #:scheduled '(baneling-nest)))
  (check-test "T2e-brain-scheduled-baneling-nest-builds-on-2base-under-attack"
              (and (find-build acts-2e 'baneling-nest) #t)
              (format "acts=~s" acts-2e))

  ;; T2f: Generalized Law 2 across Zerg `grooved-spines` (under AA threat, <4 Hydras) & Protoss `blink` (under attack)
  (define rt-2f-z (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define obs-2f-z
    (mk-live-obs #:race 'Zerg #:enemy-race 'Protoss #:frame 6600
                 #:minerals 280 #:gas 160 #:supply-used 52 #:supply-cap 76 #:army-supply 10
                 #:mharv 30 #:vharv 6 #:au z-def-units #:ab z-base-bldgs
                 #:eu (list (mk-u 2801 'phoenix 62.0 34.0 #:hp 120.0 #:shield 60.0 #:flying #t)
                            (mk-u 2802 'phoenix 63.0 34.0 #:hp 120.0 #:shield 60.0 #:flying #t))
                 #:researched '(metabolic-boost glial-reconstitution centrifical-hooks)))
  (define acts-2f-z
    (step-with-brain-auth! rt-2f-z obs-2f-z #:scheduled '(grooved-spines)))

  (define rt-2f-p (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define p-tc-bldgs
    (list (mk-u 2901 'nexus 28.0 28.0 #:hp 1000.0 #:shield 1000.0)
          (mk-u 2902 'nexus 56.0 32.0 #:hp 1000.0 #:shield 1000.0)
          (mk-u 2903 'pylon 31.0 26.0 #:hp 200.0 #:shield 200.0)
          (mk-u 2904 'warp-gate 33.0 28.0 #:hp 500.0 #:shield 500.0)
          (mk-u 2905 'cybernetics-core 30.0 24.0 #:hp 550.0 #:shield 550.0)
          (mk-u 2906 'twilight-council 26.0 25.0 #:hp 500.0 #:shield 500.0)
          (mk-u 2907 'shield-battery 33.0 29.0 #:hp 150.0 #:shield 150.0)
          (mk-u 2908 'assimilator 32.0 32.0 #:hp 300.0 #:shield 300.0 #:ah 3 #:ih 3 #:vc 1800)
          (mk-u 2909 'assimilator 24.0 32.0 #:hp 300.0 #:shield 300.0 #:ah 3 #:ih 3 #:vc 1800)))
  (define p-tc-units
    (append (mk-workers 'probe 34 2920 28.0 28.0)
            (for/list ([i (in-range 5)])
              (mk-u (+ 2970 i) 'stalker (+ 52.0 (* 0.5 i)) 33.0 #:hp 80.0 #:shield 80.0))))
  (define obs-2f-p
    (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 5800
                 #:minerals 260 #:gas 220 #:supply-used 48 #:supply-cap 70 #:army-supply 10
                 #:mharv 28 #:vharv 6 #:au p-tc-units #:ab p-tc-bldgs
                 #:eu (for/list ([i (in-range 8)])
                        (mk-u (+ 2990 i) 'stalker (+ 60.0 (* 0.5 i)) 33.0 #:hp 80.0 #:shield 80.0))
                 #:researched '(warp-gate-research)))
  (define acts-2f-p
    (step-with-brain-auth! rt-2f-p obs-2f-p #:scheduled '(blink)))
  (check-test "T2f-generalized-brain-auth-unlocks-grooved-spines-and-protoss-blink-under-pressure"
              (and (has-research? acts-2f-z 'grooved-spines)
                   (has-research? acts-2f-p 'blink))
              (format "grooved?=~a blink?=~a acts-z=~s"
                      (has-research? acts-2f-z 'grooved-spines)
                      (has-research? acts-2f-p 'blink)
                      acts-2f-z))

  ;; T2g: AA Spire gas hold guard preserved -- ground upgrades do NOT steal emergency Spire gas!
  (define rt-2g (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define z-bldgs-spire-hold
    (filter (lambda (b) (not (eq? (hash-ref b 'type #f) 'hydralisk-den))) z-base-bldgs))
  (define obs-2g
    (mk-live-obs #:race 'Zerg #:enemy-race 'Protoss #:frame 6000
                 #:minerals 220 #:gas 180 #:supply-used 48 #:supply-cap 70 #:army-supply 10
                 #:mharv 30 #:vharv 6 #:au z-def-units #:ab z-bldgs-spire-hold
                 #:eu (for/list ([i (in-range 4)])
                        (mk-u (+ 3050 i) 'carrier (+ 90.0 i) 90.0 #:hp 300.0 #:shield 150.0 #:flying #t))
                 #:researched '(metabolic-boost)))
  (define acts-2g (step-layer2-economy! rt-2g obs-2g))
  (check-test "T2g-aa-spire-gas-hold-not-stolen-by-unscheduled-ground-upgrades"
              (not (has-research? acts-2g 'glial-reconstitution))
              (format "acts=~s" acts-2g))

  ;; T2h: `saving-for` upgrade (`concussive-shells` 50M) never preempts higher-priority scheduled `engineering-bay` (125M) at 135M!
  (define rt-2h (make-live-bot-runtime #:race 'Terran))
  (define acts-2h
    (step-layer2-economy!
     rt-2h
     (hash 'frame 6800 'minerals 135 'gas 260 'supply-used 52 'supply-cap 62
           'mineral-harvesters 36 'vespene-harvesters 6
           'researched-upgrades '(stimpack combat-shield)
           'base-x 32.5 'base-y 32.5 'natural-x 50.5 'natural-y 56.5 'third-x 75.5 'third-y 75.5
           'ally-buildings (list (mk-u 101 'orbital-command 32.5 32.5 #:hp 1500.0)
                                 (mk-u 102 'orbital-command 50.5 56.5 #:hp 1500.0)
                                 (mk-u 103 'barracks 38.5 32.5 #:hp 1000.0)
                                 (mk-u 104 'barracks-techlab 41.0 32.0 #:hp 400.0)
                                 (mk-u 105 'factory 38.5 36.5 #:hp 1250.0)
                                 (mk-u 106 'factory-techlab 41.0 36.0 #:hp 400.0)
                                 (mk-u 107 'starport 38.5 40.5 #:hp 1300.0)
                                 (mk-u 108 'starport-reactor 41.0 40.0 #:hp 400.0)
                                 (mk-u 109 'refinery 30.0 35.0 #:hp 500.0)
                                 (mk-u 110 'refinery 48.0 59.0 #:hp 500.0))
           'ally-units (append (mk-workers 'scv 42 200 32.5 32.5)
                               (list (mk-u 301 'marine 52.0 56.0 #:hp 55.0)
                                     (mk-u 302 'marauder 52.5 56.0 #:hp 125.0)
                                     (mk-u 303 'siege-tank 53.0 56.0 #:hp 175.0)
                                     (mk-u 304 'medivac 53.5 56.0 #:hp 150.0 #:flying #t)))
           'enemy-units '())))
  (check-test "T2h-saving-for-concussive-shells-never-preempts-scheduled-engineering-bay"
              (and (find-build acts-2h 'engineering-bay)
                   (not (has-research? acts-2h 'concussive-shells)))
              (format "acts=~s" acts-2h)))

;; =============================================================================
;; Group 3: Law 5 -- Protoss Contested-Natural Safe Main-Interior Tech Placement
;; =============================================================================
(let ()
  (define bx 28.0) (define by 28.0)
  (define nx 56.0) (define ny 32.0)

  (define (in-safe-main? build-act)
    (and (pair? build-act)
         (let ([x (third build-act)] [y (fourth build-act)])
           (and (<= (dist2d x y bx by) 18.0)
                (< (dist2d x y bx by) (dist2d x y nx ny))
                (> (dist2d x y nx ny) 20.0)))))

  (define wall-and-main-bldgs
    (list (mk-u 4001 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:oc 1)
          (mk-u 4002 'nexus nx ny #:hp 1000.0 #:shield 1000.0 #:bp 0.6)
          (mk-u 4003 'pylon 57.0 37.0 #:hp 200.0 #:shield 200.0)
          (mk-u 4004 'pylon 31.0 25.5 #:hp 200.0 #:shield 200.0)
          (mk-u 4005 'gateway 34.5 26.0 #:hp 500.0 #:shield 500.0 #:oc 1)
          (mk-u 4006 'gateway 30.5 22.0 #:hp 500.0 #:shield 500.0 #:oc 1)
          (mk-u 4007 'assimilator 32.0 32.0 #:hp 300.0 #:shield 300.0 #:ah 3 #:ih 3 #:vc 1800)))
  (define p-open-units
    (append (mk-workers 'probe 20 4100 bx by)
            (list (mk-u 4150 'zealot 54.0 33.0 #:hp 100.0 #:shield 50.0)
                  (mk-u 4151 'zealot 55.0 33.0 #:hp 100.0 #:shield 50.0))))
  (define proxy-marauders-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 4500 i) 'marauder (+ 62.0 (* 0.5 i)) 35.0 #:hp 125.0)))

  ;; T3a: Peaceful natural-choke walling preserved (0 enemy units -> exact wall-slot-2!)
  (define rt-3a (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define obs-3a
    (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 2400
                 #:minerals 220 #:gas 50 #:supply-used 24 #:supply-cap 39 #:army-supply 4
                 #:mharv 17 #:vharv 3 #:bx bx #:by by #:nx nx #:ny ny
                 #:au p-open-units #:ab wall-and-main-bldgs #:eu '()))
  (seed-natural-choke-wall! rt-3a obs-3a #:pylon '(57.0 . 37.0) #:slot-2 '(57.5 . 43.3))
  (define acts-3a (step-layer2-economy! rt-3a obs-3a))
  (define cy-3a (find-build acts-3a 'cybernetics-core))
  (check-test "T3a-peaceful-natural-walling-preserves-exact-wall-slot-2-cybercore"
              (and cy-3a (< (dist2d (third cy-3a) (fourth cy-3a) 57.5 43.3) 1.5))
              (format "cy-3a=~s" cy-3a))

  ;; T3b: Lone scouting enemy worker at natural does NOT abort exact wall-slot-2 placement!
  (define rt-3b (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define obs-3b
    (hash-set obs-3a 'enemy-units (list (mk-u 4601 'drone 54.0 33.0 #:hp 40.0))))
  (seed-natural-choke-wall! rt-3b obs-3b #:pylon '(57.0 . 37.0) #:slot-2 '(57.5 . 43.3))
  (define acts-3b (step-layer2-economy! rt-3b obs-3b))
  (define cy-3b (find-build acts-3b 'cybernetics-core))
  (check-test "T3b-lone-enemy-worker-scout-does-not-abort-natural-wall-cybercore"
              (and cy-3b (< (dist2d (third cy-3b) (fourth cy-3b) 57.5 43.3) 1.5))
              (format "cy-3b=~s" cy-3b))

  ;; T3c: Contested natural (6 Marauders <= 22t of natural): CyberCore anchors safely in Main!
  (define rt-3c (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define obs-3c (hash-set obs-3a 'enemy-units proxy-marauders-6))
  (seed-natural-choke-wall! rt-3c obs-3c #:pylon '(57.0 . 37.0) #:slot-2 '(57.5 . 43.3))
  (define acts-3c (step-layer2-economy! rt-3c obs-3c))
  (define cy-3c (find-build acts-3c 'cybernetics-core))
  (check-test "T3c-contested-natural-marauders-route-cybercore-into-safe-main-interior"
              (in-safe-main? cy-3c)
              (format "cy-3c=~s" cy-3c))

  ;; T3d: Rebuild after peacetime natural CyberCore was sniped (warm SimCity cache on rt-3a + Marauders arrive!)
  (define rt-3d (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define obs-3d-peace
    (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 2200
                 #:minerals 220 #:gas 50 #:supply-used 24 #:supply-cap 39 #:army-supply 4
                 #:mharv 17 #:vharv 3 #:bx bx #:by by #:nx nx #:ny ny
                 #:au p-open-units #:ab wall-and-main-bldgs #:eu '()))
  (void (step-layer2-economy! rt-3d obs-3d-peace))
  ;; Simulate CyberCore #1 sniped at f=3000 while Marauders contest natural:
  (define obs-3d-rebuild
    (hash-set* obs-3d-peace 'frame 3000 'minerals 240 'enemy-units proxy-marauders-6))
  (seed-natural-choke-wall! rt-3d obs-3d-rebuild #:pylon '(57.0 . 37.0) #:slot-2 '(57.5 . 43.3))
  (define acts-3d (step-layer2-economy! rt-3d obs-3d-rebuild))
  (define cy-3d (find-build acts-3d 'cybernetics-core))
  (check-test "T3d-rebuilt-cybercore-after-wall-snipe-ignores-stale-cache-and-stays-in-main"
              (in-safe-main? cy-3d)
              (format "cy-3d=~s" cy-3d))

  ;; T3e: Contested natural Robotics Facility unlock (<4 combat units, CyberCore + 2 Stalkers + Battery) in Main!
  (define rt-3e (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define bldgs-with-cyber-bat
    (append wall-and-main-bldgs
            (list (mk-u 4008 'cybernetics-core 26.0 24.0 #:hp 550.0 #:shield 550.0)
                  (mk-u 4009 'shield-battery 33.0 29.0 #:hp 150.0 #:shield 150.0)
                  (mk-u 4010 'assimilator 24.0 32.0 #:hp 300.0 #:shield 300.0 #:ah 3 #:ih 3 #:vc 1800))))
  (define units-2stalkers
    (append (mk-workers 'probe 22 4200 bx by)
            (list (mk-u 4250 'stalker 36.0 29.0 #:hp 80.0 #:shield 80.0)
                  (mk-u 4251 'stalker 37.0 29.0 #:hp 80.0 #:shield 80.0))))
  (define obs-3e
    (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 3400
                 #:minerals 260 #:gas 140 #:supply-used 26 #:supply-cap 47 #:army-supply 4
                 #:mharv 16 #:vharv 6 #:bx bx #:by by #:nx nx #:ny ny
                 #:au units-2stalkers #:ab bldgs-with-cyber-bat #:eu proxy-marauders-6))
  (define acts-3e
    (step-with-brain-auth! rt-3e obs-3e #:scheduled '(robotics-facility)))
  (define robo-3e (find-build acts-3e 'robotics-facility))
  (check-test "T3e-contested-natural-unlocks-robotics-facility-with-2-stalkers-in-safe-main"
              (in-safe-main? robo-3e)
              (format "robo-3e=~s acts=~s" robo-3e acts-3e))

  ;; T3f: Generalized Law 5 across `twilight-council` and `stargate` under contested natural -> safe Main!
  (define rt-3f-tc (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define bldgs-with-robo
    (cons (mk-u 4011 'robotics-facility 24.5 27.5 #:hp 450.0 #:shield 450.0 #:oc 1)
          bldgs-with-cyber-bat))
  (define units-5stalkers
    (append (mk-workers 'probe 28 4300 bx by)
            (list (mk-u 4348 'immortal 34.0 29.0 #:hp 200.0 #:shield 100.0)
                  (mk-u 4349 'immortal 34.5 29.0 #:hp 200.0 #:shield 100.0))
            (for/list ([i (in-range 5)])
              (mk-u (+ 4350 i) 'stalker (+ 35.0 (* 0.5 i)) 29.0 #:hp 80.0 #:shield 80.0))))
  (define obs-3f
    (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 5000
                 #:minerals 420 #:gas 260 #:supply-used 46 #:supply-cap 62 #:army-supply 18
                 #:mharv 22 #:vharv 6 #:bx bx #:by by #:nx nx #:ny ny
                 #:au units-5stalkers #:ab bldgs-with-robo #:eu proxy-marauders-6
                 #:researched '(warp-gate-research)))
  (define acts-3f-tc (step-with-brain-auth! rt-3f-tc obs-3f #:scheduled '(twilight-council)))
  (define tc-3f (find-build acts-3f-tc 'twilight-council))

  (define rt-3f-sg (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define obs-3f-air
    (hash-set obs-3f 'enemy-units
              (append proxy-marauders-6
                      (list (mk-u 4590 'banshee 59.0 34.0 #:hp 140.0 #:flying #t)
                            (mk-u 4591 'banshee 60.0 34.0 #:hp 140.0 #:flying #t)))))
  (define acts-3f-sg (step-with-brain-auth! rt-3f-sg obs-3f-air #:scheduled '(stargate)))
  (define sg-3f (find-build acts-3f-sg 'stargate))
  (check-test "T3f-contested-natural-routes-twilight-council-and-stargate-into-safe-main"
              (and (in-safe-main? tc-3f) (in-safe-main? sg-3f))
              (format "tc=~s sg=~s" tc-3f sg-3f))

  ;; T3g: Contested natural with 0 Main Pylons (only natural wall Pylon exists) drops emergency Main Pylon!
  (define rt-3g (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define bldgs-only-nat-pylon
    (list (mk-u 4401 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:oc 1)
          (mk-u 4402 'pylon 57.0 37.0 #:hp 200.0 #:shield 200.0)
          (mk-u 4403 'gateway 61.5 40.5 #:hp 500.0 #:shield 500.0)))
  (define obs-3g
    (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 2500
                 #:minerals 200 #:gas 0 #:supply-used 18 #:supply-cap 23 #:army-supply 2
                 #:mharv 17 #:vharv 0 #:bx bx #:by by #:nx nx #:ny ny
                 #:au (append (mk-workers 'probe 17 4410 bx by)
                              (list (mk-u 4450 'zealot 54.0 34.0 #:hp 100.0 #:shield 50.0)))
                 #:ab bldgs-only-nat-pylon #:eu proxy-marauders-6))
  (define acts-3g (step-layer2-economy! rt-3g obs-3g))
  (define pyl-3g (find-build acts-3g 'pylon))
  (check-test "T3g-contested-natural-with-zero-main-pylons-drops-emergency-inmain-pylon"
              (and pyl-3g (<= (dist2d (third pyl-3g) (fourth pyl-3g) bx by) 14.0))
              (format "pyl-3g=~s acts=~s" pyl-3g acts-3g)))

(printf "\n=== Summary: ~a passed, ~a failed ===\n" pass-count fail-count)
(unless (= fail-count 0)
  (exit 1))
