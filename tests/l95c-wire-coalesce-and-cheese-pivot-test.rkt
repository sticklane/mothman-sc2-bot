#lang racket/base

;; =============================================================================
;; `tests/l95c-wire-coalesce-and-cheese-pivot-test.rkt`
;; Verification for Loop 95C Lane 3:
;;   Part A: Intra-Step Per-Tag P2 Coalescing & Distance-Scaled Marching Tolerance
;;           (`govern-sc2-wire-actions!` in `lib/sc2-protobuf-ws.rkt`)
;;   Part B: Version C Stalled-Cheese Macro Graduation (`245s` / `285s` horizons
;;           in `lib/bot-runtime.rkt`, preserving winning cheeses & `< 330s` Prism)
;;   Part C: Terran 1-Base Blocked/Contested-Natural In-Main High-Ground `CC#2`
;;           Fallback (`terran-natural-contested-18t?`,
;;           `find-terran-1base-inmain-cc-spot`, & L2 runtime execution)
;; =============================================================================

(require racket/list
         racket/math
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-protobuf-ws.rkt"
         "../lib/bot-runtime.rkt"
         (submod "../lib/bot-runtime.rkt" test-helpers))

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define total-checks 0)
(define failed-checks 0)

(define (check-true label cond-val [detail ""])
  (set! total-checks (add1 total-checks))
  (if cond-val
      (printf "  [PASS] ~a\n" label)
      (begin
        (set! failed-checks (add1 failed-checks))
        (printf "  [FAIL] ~a ~a\n" label detail))))

(define (check-eqv label actual expected)
  (set! total-checks (add1 total-checks))
  (if (equal? actual expected)
      (printf "  [PASS] ~a\n" label)
      (begin
        (set! failed-checks (add1 failed-checks))
        (printf "  [FAIL] ~a: expected ~s, got ~s\n" label expected actual))))

(define (gov-rolling-apm-used gov)
  (for/sum ([ev (in-list (vector-ref (struct->vector gov) 8))])
    (cdr ev)))

(define (mk-wire-unit tag utype alliance x y
                      #:hp [hp 100.0]
                      #:rad [rad 0.75]
                      #:orders [ords '()]
                      #:assigned [asgn 0]
                      #:ideal [idl 0]
                      #:mins [mins 0]
                      #:gas [gas 0]
                      #:fly? [fly? #f]
                      #:z [z-override #f])
  (define z (or z-override (if fly? 12.0 8.0)))
  (sc2-unit 1 alliance tag utype (if (= alliance 1) 1 (if (= alliance 4) 2 0))
            (sc2-point3d x y z) 0.0 rad 1.0 0 #f #t #f
            hp hp 0.0 0.0 50.0 200.0 mins gas fly? #f #f #t #f
            ords 0 '() asgn idl 0.0 0 0 0 0 '() 0 0))

(define (mk-wire-obs loop minerals vespene units [cam-pt #f])
  (sc2-observation loop
                   (sc2-player-common 1 minerals vespene 200 60 30 30 0 0 0 0)
                   units '() '()
                   (and cam-pt (sc2-point3d (car cam-pt) (cdr cam-pt) 0.0))
                   '() '() '() '() '() '()))

(define (mk-u id type x y
              #:hp [hp 100.0]
              #:max-hp [max-hp #f]
              #:shield [sh 0.0]
              #:build-progress [bp 1.0]
              #:assigned [asgn 0]
              #:ideal [idl 0])
  (hash 'id id
        'type type
        'x x
        'y y
        'hp hp
        'max-hp (or max-hp hp)
        'shield sh
        'max-shield sh
        'build-progress bp
        'assigned-harvesters asgn
        'ideal-harvesters idl
        'order-count 0
        'order-ability-id 0))

(define (mk-workers sym cnt start-id bx by)
  (for/list ([i (in-range cnt)])
    (mk-u (+ start-id i) sym (+ bx (* 0.25 (modulo i 6))) (+ by (* 0.25 (quotient i 6))) #:hp 45.0)))

(printf "=================================================================\n")
(printf "SUITE: L95C Intra-Step Wire Coalesce, Cheese Pivot & Terran CC#2\n")
(printf "=================================================================\n")

;; -----------------------------------------------------------------------------
;; 1. Part A: Intra-Step Per-Tag P2 Coalescing & Distance-Scaled March Tolerance
;; -----------------------------------------------------------------------------
(printf "[1/3] Testing Part A: Intra-step P2 coalescing & distance-scaled march tolerance...\n")
(let ()
  ;; (A1) Intra-step full tag supersede + orphaned framing-camera-cmd? drop + 0 extra APM!
  (define gov-intra (make-wire-apm-governor #:max-apm 760.0))
  (define orphan-fcam (mark-framing-camera-cmd! (sc2-raw-camera-move 60.0 60.0 0.0) 45.0))
  (define cmd-early-move (sc2-raw-unit-command 16 (sc2-point2d 60.0 60.0) 0 '(1001 1002) #f))
  (define cmd-mid-atk    (sc2-raw-unit-command 23 (sc2-point2d 75.0 75.0) 0 '(1001) #f))
  (define cmd-last-atk   (sc2-raw-unit-command 23 (sc2-point2d 90.0 90.0) 0 '(1001 1002) #f))
  (define out-intra
    (govern-sc2-wire-actions!
     gov-intra
     (list orphan-fcam cmd-early-move cmd-mid-atk cmd-last-atk)
     100))
  (check-eqv "A1-intra-step-full-supersede-keeps-only-last-cmd"
             (length out-intra) 1)
  (check-true "A2-intra-step-winner-is-last-cmd-and-orphan-fcam-dropped"
              (and (sc2-raw-unit-command? (first out-intra))
                   (= (sc2-raw-unit-command-ability-id (first out-intra)) 23)
                   (equal? (sc2-raw-unit-command-unit-tags (first out-intra)) '(1001 1002))
                   (= (sc2-point2d-x (sc2-raw-unit-command-target-pos (first out-intra))) 90.0)
                   (not (ormap sc2-raw-camera-move? out-intra))
                   (= (gov-rolling-apm-used gov-intra) 2)
                   (= (hash-ref (get-wire-apm-drop-stats gov-intra) 'total -1) 0)))

  ;; (A3) Intra-step partial squad pruning: overlapping tag 2002 pruned from earlier Move(16),
  ;;      non-overlapping tag 2001 preserved on Move(16), and '(2002 2003) kept on last Attack(23)!
  (define gov-part (make-wire-apm-governor #:max-apm 760.0))
  (define out-part
    (govern-sc2-wire-actions!
     gov-part
     (list (sc2-raw-unit-command 16 (sc2-point2d 44.0 44.0) 0 '(2001 2002) #f)
           (sc2-raw-unit-command 23 (sc2-point2d 88.0 88.0) 0 '(2002 2003) #f))
     120))
  (define part-c16 (findf (lambda (c) (= (sc2-raw-unit-command-ability-id c) 16)) out-part))
  (define part-c23 (findf (lambda (c) (= (sc2-raw-unit-command-ability-id c) 23)) out-part))
  (check-true "A3-intra-step-partial-tag-pruning-preserves-disjoint-tags"
              (and (= (length out-part) 2)
                   part-c16
                   part-c23
                   (equal? (sc2-raw-unit-command-unit-tags part-c16) '(2001))
                   (equal? (sc2-raw-unit-command-unit-tags part-c23) '(2002 2003))))

  ;; (A4) Urgent survival & queued commands & loop=0 are NEVER pruned by intra-step coalescing!
  (define gov-urg (make-wire-apm-governor #:max-apm 760.0))
  (define urg-cmd (mark-urgent-survival-cmd! (sc2-raw-unit-command 16 (sc2-point2d 30.0 30.0) 0 '(3001) #f)))
  (define queued-cmd (sc2-raw-unit-command 16 (sc2-point2d 35.0 35.0) 0 '(3002) #t))
  (define p2-after (sc2-raw-unit-command 23 (sc2-point2d 50.0 50.0) 0 '(3001 3002) #f))
  (define out-urg (govern-sc2-wire-actions! gov-urg (list urg-cmd queued-cmd p2-after) 140))
  (define out-loop0
    (govern-sc2-wire-actions!
     (make-wire-apm-governor #:max-apm 760.0)
     (list (sc2-raw-unit-command 16 (sc2-point2d 40.0 40.0) 0 '(3090) #f)
           (sc2-raw-unit-command 23 (sc2-point2d 60.0 60.0) 0 '(3090) #f))
     0))
  (check-true "A4-intra-step-preserves-urgent-queued-and-loop0"
              (and (= (length out-urg) 3)
                   (= (length out-loop0) 2)))

  ;; (A5) Distance-scaled inter-step tolerance at <= 10.0t (`dist_to_target = 8.0t`):
  ;;      <= 0.75t (`0.60t`) coalesces, while `0.95t > 0.75t` sharp tactical micro passes!
  (define gov-close (make-wire-apm-governor #:max-apm 760.0))
  (define u-close
    (mk-wire-unit 4001 48 1 50.0 50.0
                  #:orders (list (sc2-unit-order 23 (sc2-point3d 58.0 50.0 8.0) 0 0.0))))
  (void (govern-sc2-wire-actions!
         gov-close
         (list (sc2-raw-unit-command 23 (sc2-point2d 58.0 50.0) 0 '(4001) #f))
         200))
  ;; At 204 (+4f), unit at (50,50), target (58.0, 50.6): dist_to_target ~ 8.02t <= 10.0t, shift = 0.60t <= 0.75t -> coalesced!
  (define out-close-sub
    (govern-sc2-wire-actions!
     gov-close
     (list (sc2-raw-unit-command 23 (sc2-point2d 58.0 50.6) 0 '(4001) #f))
     204 (mk-wire-obs 204 200 100 (list u-close))))
  ;; At 206 (+6f), target (58.0, 50.95): dist_to_target ~ 8.06t <= 10.0t, shift = 0.95t > 0.75t -> passes!
  (define out-close-kite
    (govern-sc2-wire-actions!
     gov-close
     (list (sc2-raw-unit-command 23 (sc2-point2d 58.0 50.95) 0 '(4001) #f))
     206 (mk-wire-obs 206 200 100 (list u-close))))
  (check-true "A5-close-le-10t-keeps-sharp-075t-micro-envelope"
              (and (null? out-close-sub)
                   (= (length out-close-kite) 1)))

  ;; (A6) Long cross-map march (`dist_to_target = 25.0t > 16.0t`):
  ;;      `eff_eps = min(3.2, 0.14 * 25.0) = 3.2t` & `eff_win = 12f`:
  ;;      `3.0t` target shift coalesces at +4f (204) AND +12f (212) with 0 extra APM & 0 drops,
  ;;      while `3.5t > 3.2t` shift OR `+13f > 12f` passes immediately!
  (define gov-march (make-wire-apm-governor #:max-apm 760.0))
  (define u-march
    (mk-wire-unit 4101 110 1 50.0 50.0
                  #:orders (list (sc2-unit-order 23 (sc2-point3d 75.0 50.0 8.0) 0 0.0))))
  (void (govern-sc2-wire-actions!
         gov-march
         (list (sc2-raw-unit-command 23 (sc2-point2d 75.0 50.0) 0 '(4101) #f))
         300))
  (define apm-march-300 (gov-rolling-apm-used gov-march))
  ;; +4f (304) and +12f (312): target (75.0, 53.0) -> dist_to_target ~ 25.18t, shift = 3.0t <= 3.2t -> coalesced!
  (define out-march-304
    (govern-sc2-wire-actions!
     gov-march
     (list (sc2-raw-unit-command 23 (sc2-point2d 75.0 53.0) 0 '(4101) #f))
     304 (mk-wire-obs 304 200 100 (list u-march))))
  (define out-march-312
    (govern-sc2-wire-actions!
     gov-march
     (list (sc2-raw-unit-command 23 (sc2-point2d 75.0 53.0) 0 '(4101) #f))
     312 (mk-wire-obs 312 200 100 (list u-march))))
  (define apm-march-312 (gov-rolling-apm-used gov-march))
  ;; +13f (313 > 12f window): passes immediately!
  (define out-march-313
    (govern-sc2-wire-actions!
     gov-march
     (list (sc2-raw-unit-command 23 (sc2-point2d 75.0 53.0) 0 '(4101) #f))
     313 (mk-wire-obs 313 200 100 (list u-march))))
  ;; At 317 (+4f from 313): 3.5t shift (53.0 -> 56.5) > 3.2t cap -> passes immediately!
  (define out-march-bigshift
    (govern-sc2-wire-actions!
     gov-march
     (list (sc2-raw-unit-command 23 (sc2-point2d 75.0 56.5) 0 '(4101) #f))
     317 (mk-wire-obs 317 200 100 (list u-march))))
  (check-true "A6-march-25t-coalesces-3t-shift-up-to-12f-zero-apm-zero-drops"
              (and (null? out-march-304)
                   (null? out-march-312)
                   (= apm-march-312 apm-march-300)
                   (= (hash-ref (get-wire-apm-drop-stats gov-march) 'total -1) 0)
                   (= (length out-march-313) 1)
                   (= (length out-march-bigshift) 1)))

  ;; (A7) Mid-range march (`dist_to_target = 14.0t`: > 10.0t and <= 16.0t) & idle unit bypass:
  ;;      `eff_eps = 1.96t` (`1.8t` coalesces at +8f), window stays `8f` (+10f passes), idle unit passes!
  (define gov-mid (make-wire-apm-governor #:max-apm 760.0))
  (define u-mid
    (mk-wire-unit 4201 110 1 50.0 50.0
                  #:orders (list (sc2-unit-order 16 (sc2-point3d 64.0 50.0 8.0) 0 0.0))))
  (define u-idle (mk-wire-unit 4201 110 1 50.0 50.0 #:orders '()))
  (void (govern-sc2-wire-actions!
         gov-mid
         (list (sc2-raw-unit-command 16 (sc2-point2d 64.0 50.0) 0 '(4201) #f))
         400))
  (define out-mid-408
    (govern-sc2-wire-actions!
     gov-mid
     (list (sc2-raw-unit-command 16 (sc2-point2d 64.0 51.8) 0 '(4201) #f))
     408 (mk-wire-obs 408 200 100 (list u-mid))))
  (define out-mid-410
    (govern-sc2-wire-actions!
     gov-mid
     (list (sc2-raw-unit-command 16 (sc2-point2d 64.0 51.8) 0 '(4201) #f))
     410 (mk-wire-obs 410 200 100 (list u-mid))))
  (define out-mid-idle
    (govern-sc2-wire-actions!
     gov-mid
     (list (sc2-raw-unit-command 16 (sc2-point2d 64.0 51.8) 0 '(4201) #f))
     414 (mk-wire-obs 414 200 100 (list u-idle))))
  (check-true "A7-mid-14t-uses-8f-window-and-idle-unit-never-suppressed"
              (and (null? out-mid-408)
                   (= (length out-mid-410) 1)
                   (= (length out-mid-idle) 1))))

;; -----------------------------------------------------------------------------
;; 2. Part B: Version C Stalled-Cheese Macro Graduation (`245s` / `285s`)
;; -----------------------------------------------------------------------------
(printf "[2/3] Testing Part B: Version C stalled-cheese graduation at 245s/285s & exemptions...\n")
(let ()
  ;; (B1) 245s (f=5488) 1-base stalled cheese (`cur-th = 1`, `enemy-confirmed-bases = 2`,
  ;;      `enemy-workers-killed = 2 < 4`, `my-army-val = 200 < max(250, 0.85 * 500)`):
  ;;      immediately graduates `cheese-mode-active? -> #f` & `'fallback`!
  (define rt-stall-1b
    (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                           #:cheese-mode? #t #:cheese-profile 'pvt-proxy-4gate-zealot-stalker))
  (hash-set! (rt-cheese-state rt-stall-1b) 'committed? #t)
  (hash-set! (rt-cheese-state rt-stall-1b) 'cheese-phase 'commit)
  (void
   (step-layer2-economy!
    rt-stall-1b
    (hash 'frame 5488 ;; 245.0s
          'race 'Protoss 'enemy-race 'Terran
          'minerals 300 'gas 50 'supply-used 28 'supply-cap 46 'supply-left 18
          'mineral-harvesters 18 'vespene-harvesters 3
          'base-x 32.5 'base-y 32.5 'natural-x 56.5 'natural-y 32.5
          'enemy-x 160.5 'enemy-y 160.5
          'enemy-workers-killed 2
          'ally-buildings (list (mk-u 5001 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                                (mk-u 5002 'gateway 96.0 96.0 #:hp 500.0 #:shield 500.0))
          'ally-units (append (list (mk-u 5010 'zealot 110.0 110.0 #:hp 100.0 #:shield 50.0)
                                    (mk-u 5011 'zealot 111.0 110.0 #:hp 100.0 #:shield 50.0))
                              (mk-workers 'probe 21 5020 32.5 32.5))
          'enemy-buildings (list (mk-u 5901 'command-center 160.5 160.5 #:hp 1500.0)
                                 (mk-u 5902 'orbital-command 136.5 160.5 #:hp 1500.0))
          'enemy-units (list (mk-u 5910 'siege-tank-sieged 134.0 156.0 #:hp 175.0)
                             (mk-u 5911 'marine 135.0 156.0 #:hp 45.0)
                             (mk-u 5912 'marine 136.0 156.0 #:hp 45.0)
                             (mk-u 5913 'marine 137.0 156.0 #:hp 45.0)
                             (mk-u 5914 'marine 138.0 156.0 #:hp 45.0)))))
  (check-true "B1-stalled-1base-cheese-at-245s-aborts-to-full-macro"
              (and (not (cheese-mode-active? rt-stall-1b))
                   (eq? (rt-cheese-phase rt-stall-1b) 'fallback)))

  ;; (B2) 285s (f=6384) held 2-base follow-up army deficit (`cur-th = 2`, `enemy-army-val = 700 >= 550`,
  ;;      `my-army-val = 300 < 0.65 * 700 = 455`, even with 5 worker kills!):
  (define rt-stall-2b
    (make-live-bot-runtime #:bot-name 'Mothman-ZC #:race 'Zerg
                           #:cheese-mode? #t #:cheese-profile 'zvp-19d-speedling-roach-ravager))
  (hash-set! (rt-cheese-state rt-stall-2b) 'committed? #t)
  (hash-set! (rt-cheese-state rt-stall-2b) 'cheese-phase 'follow-up)
  (void
   (step-layer2-economy!
    rt-stall-2b
    (hash 'frame 6384 ;; 285.0s
          'race 'Zerg 'enemy-race 'Protoss
          'minerals 250 'gas 50 'supply-used 38 'supply-cap 58 'supply-left 20
          'mineral-harvesters 20 'vespene-harvesters 3
          'base-x 32.5 'base-y 32.5 'natural-x 56.5 'natural-y 32.5
          'enemy-x 160.5 'enemy-y 160.5
          'enemy-workers-killed 5
          'ally-buildings (list (mk-u 5101 'hatchery 32.5 32.5 #:hp 1500.0)
                                (mk-u 5102 'hatchery 56.5 32.5 #:hp 1500.0)
                                (mk-u 5103 'spawning-pool 36.5 32.5 #:hp 1000.0))
          'ally-units (append (list (mk-u 5110 'roach 90.0 90.0 #:hp 145.0)
                                    (mk-u 5111 'roach 91.0 90.0 #:hp 145.0)
                                    (mk-u 5112 'roach 92.0 90.0 #:hp 145.0))
                              (mk-workers 'drone 23 5120 32.5 32.5))
          'enemy-buildings (list (mk-u 5920 'nexus 160.5 160.5 #:hp 1000.0 #:shield 1000.0)
                                 (mk-u 5921 'nexus 136.5 160.5 #:hp 1000.0 #:shield 1000.0))
          'enemy-units (list (mk-u 5930 'immortal 132.0 154.0 #:hp 200.0 #:shield 100.0)
                             (mk-u 5931 'immortal 133.0 154.0 #:hp 200.0 #:shield 100.0)))))
  (check-true "B2-held-followup-army-deficit-at-285s-aborts-to-full-macro"
              (and (not (cheese-mode-active? rt-stall-2b))
                   (eq? (rt-cheese-phase rt-stall-2b) 'fallback)))

  ;; (B3) Winning cheese (`enemy-workers-killed = 6 >= 4` & strong army `>= 0.85x` at 255s) stays active!
  (define rt-win-ch
    (make-live-bot-runtime #:bot-name 'Mothman-TC #:race 'Terran
                           #:cheese-mode? #t #:cheese-profile 'tvp-proxy-2rax-marauder))
  (hash-set! (rt-cheese-state rt-win-ch) 'committed? #t)
  (hash-set! (rt-cheese-state rt-win-ch) 'cheese-phase 'commit)
  (void
   (step-layer2-economy!
    rt-win-ch
    (hash 'frame 5712 ;; 255.0s
          'race 'Terran 'enemy-race 'Protoss
          'minerals 200 'gas 50 'supply-used 36 'supply-cap 46 'supply-left 10
          'mineral-harvesters 16 'vespene-harvesters 3
          'base-x 32.5 'base-y 32.5 'natural-x 56.5 'natural-y 32.5
          'enemy-x 160.5 'enemy-y 160.5
          'enemy-workers-killed 6
          'ally-buildings (list (mk-u 5201 'orbital-command 32.5 32.5 #:hp 1500.0)
                                (mk-u 5202 'barracks 100.0 100.0 #:hp 1000.0)
                                (mk-u 5203 'barracks 104.0 100.0 #:hp 1000.0))
          'ally-units (append (for/list ([i (in-range 6)])
                                (mk-u (+ 5210 i) 'marauder (+ 128.0 i) 130.0 #:hp 125.0))
                              (mk-workers 'scv 19 5230 32.5 32.5))
          'enemy-buildings (list (mk-u 5940 'nexus 160.5 160.5 #:hp 1000.0 #:shield 1000.0)
                                 (mk-u 5941 'nexus 136.5 160.5 #:hp 1000.0 #:shield 1000.0))
          'enemy-units (list (mk-u 5942 'stalker 135.0 156.0 #:hp 80.0 #:shield 80.0)))))
  (check-true "B3-winning-cheese-preserved-not-aborted"
              (cheese-mode-active? rt-win-ch))

  ;; (B4) `pvz-32p-8gate-chargelot-prism` with live `warp-prism` at < 330s (e.g. 265s = f=5936, < 850M)
  ;;      is protected by `prism-wave-bank?` even on 1-2 bases before warp-in!
  (define rt-prism
    (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                           #:cheese-mode? #t #:cheese-profile 'pvz-32p-8gate-chargelot-prism))
  (void
   (step-layer2-economy!
    rt-prism
    (hash 'frame 5936 ;; 265.0s (< 330s)
          'race 'Protoss 'enemy-race 'Zerg
          'minerals 500 'gas 0 'supply-used 40 'supply-cap 62 'supply-left 22
          'mineral-harvesters 28 'vespene-harvesters 4
          'base-x 32.5 'base-y 32.5 'natural-x 56.5 'natural-y 32.5
          'enemy-x 160.5 'enemy-y 160.5
          'enemy-workers-killed 0
          'ally-buildings (list (mk-u 5301 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0))
          'ally-units (append (list (mk-u 5310 'warp-prism 110.0 110.0 #:hp 80.0 #:shield 100.0))
                              (mk-workers 'probe 32 5320 32.5 32.5))
          'enemy-buildings (list (mk-u 5950 'hatchery 160.5 160.5 #:hp 1500.0)
                                 (mk-u 5951 'hatchery 136.5 160.5 #:hp 1500.0))
          'enemy-units (for/list ([i (in-range 5)])
                         (mk-u (+ 5960 i) 'roach (+ 132.0 i) 154.0 #:hp 145.0)))))
  (check-true "B4-pvz-8gate-chargelot-prism-under-330s-exempt-from-abort"
              (cheese-mode-active? rt-prism))

  ;; (B5) Standard macro (`cheese-mode? = #f`) stays `#f` with zero cheese-state activation!
  (define rt-std (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran #:cheese-mode? #f))
  (check-true "B5-normal-non-cheese-runtime-unaffected"
              (not (cheese-mode-active? rt-std))))

;; -----------------------------------------------------------------------------
;; 3. Part C: Terran 1-Base Blocked/Contested-Natural In-Main High-Ground CC#2
;; -----------------------------------------------------------------------------
(printf "[3/3] Testing Part C: Terran 1-base blocked/contested natural high-ground CC#2 fallback...\n")
(let ()
  (define bx 32.5)
  (define by 32.5)
  (define nx 56.5)
  (define ny 38.5)

  ;; (C1) `terran-natural-contested-18t?` detects Photon Cannons / Pylons / threats within 18.0t of natural,
  ;;      while ignoring harmless Overlords and distant (> 18.0t) enemies!
  (check-true "C1-natural-contested-18t-detects-cannon-at-15t"
              (terran-natural-contested-18t?
               nx ny bx by
               '()
               (list (mk-u 9001 'photon-cannon 43.0 34.0 #:hp 150.0 #:shield 150.0))))
  (check-true "C2-natural-contested-18t-ignores-overlord-and-distant-enemies"
              (not (terran-natural-contested-18t?
                    nx ny bx by
                    (list (mk-u 9002 'overlord 55.0 38.0 #:hp 200.0)
                          (mk-u 9003 'stalker 90.0 90.0 #:hp 80.0 #:shield 80.0))
                    (list (mk-u 9004 'nexus 140.0 140.0 #:hp 1000.0 #:shield 1000.0)))))

  ;; (C3) `find-terran-1base-inmain-cc-spot` enforces 5x5 half-tile grid, >= 4.5t clear of ramp wall,
  ;;      >= 4.5t clear of geysers & Main Town Hall, and Main high-ground elevation!
  (define ramp-pts '((42.5 . 36.5) (43.5 . 34.5) (41.5 . 38.5)))
  (define main-geysers (list (hash 'x 26.5 'y 38.5) (hash 'x 38.5 'y 25.5)))
  (define main-minerals
    (for/list ([i (in-range 8)])
      (hash 'x 24.5 'y (+ 27.5 i))))
  (define main-bldgs
    (list (mk-u 6001 'orbital-command bx by #:hp 1500.0)
          (mk-u 6002 'barracks 43.5 34.5 #:hp 1000.0)
          (mk-u 6003 'supply-depot 42.5 36.5 #:hp 400.0)
          (mk-u 6004 'supply-depot 41.5 38.5 #:hp 400.0)
          (mk-u 6005 'refinery 26.5 38.5 #:hp 500.0)))
  (define mock-grids
    (hash 'width 128
          'height 128
          'placement-ref (lambda (ix iy)
                           ;; High-ground plateau [18..43] x [18..46] buildable; natural [46..70] lower
                           (if (and (>= ix 18) (<= ix 70) (>= iy 18) (<= iy 60)) 1 0))
          'pathing-ref (lambda (ix iy)
                         (if (and (>= ix 18) (<= ix 70) (>= iy 18) (<= iy 60)) 1 0))
          'height-ref (lambda (ix iy)
                        ;; High ground (<= 43) has height 12.0; low ground (> 43) has height 8.0!
                        (if (<= ix 43) 12.0 8.0))))
  (define hg-spot
    (find-terran-1base-inmain-cc-spot
     bx by nx ny
     #:ally-bldgs main-bldgs
     #:ramp-wall-pts ramp-pts
     #:geysers main-geysers
     #:mineral-patches main-minerals
     #:map-grids mock-grids))
  (check-true "C3-inmain-cc-spot-valid-5x5-high-ground-and-45t-clear-of-wall-geysers-th"
              (and (pair? hg-spot)
                   (= (- (car hg-spot) (floor (car hg-spot))) 0.5)
                   (= (- (cdr hg-spot) (floor (cdr hg-spot))) 0.5)
                   ;; Strictly on high ground (cx + 2.5 <= 44 -> all 25 cells ix <= 43 at height 12.0)
                   (<= (+ (car hg-spot) 2.5) 44.0)
                   ;; >= 4.5t clear of Main Town Hall
                   (>= (dist2d (car hg-spot) (cdr hg-spot) bx by) 4.5)
                   ;; >= 4.5t clear of every ramp wall slot
                   (for/and ([wp (in-list ramp-pts)])
                     (>= (dist2d (car hg-spot) (cdr hg-spot) (car wp) (cdr wp)) 4.5))
                   ;; >= 4.5t clear of every geyser
                   (for/and ([g (in-list main-geysers)])
                     (>= (dist2d (car hg-spot) (cdr hg-spot) (hash-ref g 'x) (hash-ref g 'y)) 4.5)))
              (format "hg-spot=~s" hg-spot))

  ;; (C4) End-to-end `Mothman-T` (`step-layer2-economy!`) on 1 base (`0` pending CC, `450M`)
  ;;      when enemy Photon Cannons + Pylons contest the natural within 18.0t (even past 3:35 = f=5000!):
  ;;      MUST emit `(build command-center hx hy)` on Main high ground (NOT `(expand ...)` and NOT locked)!
  (define rt-t-cannon (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-t-cannon
    (step-layer2-economy!
     rt-t-cannon
     (hash 'frame 5000
           'race 'Terran 'enemy-race 'Protoss
           'minerals 450 'gas 100
           'supply-used 28 'supply-cap 39 'supply-left 11
           'mineral-harvesters 18 'vespene-harvesters 3
           'base-x bx 'base-y by
           'natural-x nx 'natural-y ny
           'third-x 34.5 'third-y 70.5
           'enemy-x 160.5 'enemy-y 136.5
           'expansion-pads (list (cons nx ny) (cons 34.5 70.5))
           'geysers main-geysers
           'mineral-patches main-minerals
           'map-grids mock-grids
           'terran-ramp-wall (hash 'depot-1 (cons 42.5 36.5)
                                   'barracks (cons 43.5 34.5)
                                   'depot-2 (cons 41.5 38.5))
           'ally-buildings (cons (mk-u 6006 'bunker 39.5 35.5 #:hp 400.0) main-bldgs)
           'ally-units (append (for/list ([i (in-range 6)])
                                 (mk-u (+ 6100 i) 'marine (+ 38.0 (* 0.4 i)) 35.0 #:hp 45.0))
                               (mk-workers 'scv 21 6200 bx by))
           'enemy-buildings (list (mk-u 6901 'pylon 49.5 36.5 #:hp 200.0 #:shield 200.0)
                                  (mk-u 6902 'photon-cannon 51.5 37.5 #:hp 150.0 #:shield 150.0))
           'enemy-units '())))
  (define hg-cc-act
    (findf (lambda (a)
             (and (list? a) (= (length a) 4)
                  (eq? (first a) 'build)
                  (eq? (second a) 'command-center)))
           acts-t-cannon))
  (define any-nat-expand-act?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'expand))) acts-t-cannon))
  (check-true "C4-mothman-t-1base-cannon-rush-emits-inmain-highground-cc2"
              (and (pair? hg-cc-act)
                   (not any-nat-expand-act?)
                   (<= (dist2d (third hg-cc-act) (fourth hg-cc-act) bx by) 14.5)
                   (>= (dist2d (third hg-cc-act) (fourth hg-cc-act) bx by) 4.5)
                   (for/and ([wp (in-list ramp-pts)])
                     (>= (dist2d (third hg-cc-act) (fourth hg-cc-act) (car wp) (cdr wp)) 4.5)))
              (format "acts=~s" acts-t-cannon))

  ;; (C5) End-to-end `Mothman-T` on 1 base when natural expansion placement returns `#f` (`expansion-pads = '()`,
  ;;      no uncamped pads available): falls back cleanly to `(build command-center hx hy)` in-main!
  (define rt-t-nopad (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-t-nopad
    (step-layer2-economy!
     rt-t-nopad
     (hash 'frame 3200
           'race 'Terran 'enemy-race 'Zerg
           'minerals 450 'gas 50
           'supply-used 24 'supply-cap 39 'supply-left 15
           'mineral-harvesters 18 'vespene-harvesters 3
           'base-x bx 'base-y by
           'natural-x nx 'natural-y ny
           'enemy-x 160.5 'enemy-y 136.5
           'expansion-pads '()
           'geysers main-geysers
           'mineral-patches main-minerals
           'ally-buildings main-bldgs
           'ally-units (append (list (mk-u 6301 'marine 38.0 34.0 #:hp 45.0)
                                     (mk-u 6302 'marine 38.5 34.0 #:hp 45.0))
                               (mk-workers 'scv 20 6320 bx by))
           'enemy-units (list (mk-u 6950 'roach 54.0 38.0 #:hp 145.0))
           'enemy-buildings '())))
  (check-true "C5-mothman-t-1base-when-nat-placement-nil-emits-inmain-cc2"
              (ormap (lambda (a)
                       (and (list? a) (= (length a) 4)
                            (eq? (first a) 'build)
                            (eq? (second a) 'command-center)
                            (<= (dist2d (third a) (fourth a) bx by) 14.5)))
                     acts-t-nopad)
              (format "acts=~s" acts-t-nopad))

  ;; (C6) End-to-end `Mothman-TC` (`cheese-mode? = #t`, Reaper FE `tvz-reaper-fe-hellion-banshee`)
  ;;      when natural is contested within 18.0t: builds `CC#2` safely on Main high ground instead of `(expand nat-x nat-y)`!
  (define rt-tc-fe
    (make-live-bot-runtime #:bot-name 'Mothman-TC #:race 'Terran
                           #:cheese-mode? #t #:cheese-profile 'tvz-reaper-fe-hellion-banshee))
  (define acts-tc-fe
    (step-layer2-economy!
     rt-tc-fe
     (hash 'frame 2400
           'race 'Terran 'enemy-race 'Zerg
           'minerals 600 'gas 50
           'supply-used 21 'supply-cap 39 'supply-left 18
           'mineral-harvesters 17 'vespene-harvesters 3
           'base-x bx 'base-y by
           'natural-x nx 'natural-y ny
           'enemy-x 160.5 'enemy-y 136.5
           'geysers main-geysers
           'mineral-patches main-minerals
           'ally-buildings main-bldgs
           'ally-units (append (list (mk-u 6401 'reaper 60.0 60.0 #:hp 60.0))
                               (mk-workers 'scv 20 6420 bx by))
           'enemy-units (list (mk-u 6960 'roach 52.0 37.5 #:hp 145.0)
                              (mk-u 6961 'roach 53.0 38.5 #:hp 145.0))
           'enemy-buildings '())))
  (check-true "C6-mothman-tc-cheese-1base-contested-nat-falls-back-to-inmain-cc2"
              (and (ormap (lambda (a)
                            (and (list? a) (= (length a) 4)
                                 (eq? (first a) 'build)
                                 (eq? (second a) 'command-center)
                                 (<= (dist2d (third a) (fourth a) bx by) 14.5)))
                          acts-tc-fe)
                   (not (ormap (lambda (a) (and (pair? a) (eq? (car a) 'expand))) acts-tc-fe)))
              (format "acts=~s" acts-tc-fe))

  ;; (C7) Wire-level roundtrip (`translate-bot-actions->sc2-raw-commands`) on in-main `(build command-center hx hy)`:
  ;;      emits ability `318` strictly on Main high-ground elevation (never redirected to natural or low ground)!
  (define gw 96)
  (define gh 96)
  (define pl-bytes (make-bytes (* gw gh) 1))
  (define th-bytes (make-bytes (* gw gh) 64))
  (for* ([iy (in-range 18 46)]
         [ix (in-range 18 44)])
    (bytes-set! th-bytes (+ (* iy gw) ix) 96))
  (define pl-grid-wire (sc2-image-grid 8 gw gh pl-bytes #f #f))
  (define th-grid-wire (sc2-image-grid 8 gw gh th-bytes #f #f))
  (define gi-wire
    (sc2-game-info "SyntheticPlateau" "" '() (cons gw gh)
                   (hash 'x0 4 'y0 4 'x1 (- gw 4) 'y1 (- gh 4))
                   (list (sc2-point2d bx by) (sc2-point2d 80.5 80.5))
                   pl-grid-wire th-grid-wire pl-grid-wire))
  (define wire-cc1 (mk-wire-unit 7001 18 1 bx by #:hp 1500.0 #:rad 2.75))
  (define wire-scv (mk-wire-unit 7002 45 1 34.5 32.5 #:hp 45.0 #:rad 0.375))
  (define wire-cmds
    (translate-bot-actions->sc2-raw-commands
     (list (list 'build 'command-center (car hg-spot) (cdr hg-spot)))
     (mk-wire-obs 5000 450 100 (list wire-cc1 wire-scv))
     #:game-info gi-wire))
  (define cc-wire-cmd
    (findf (lambda (c) (and (sc2-raw-unit-command? c) (= (sc2-raw-unit-command-ability-id c) 318)))
           wire-cmds))
  (check-true "C7-wire-translate-inmain-cc2-stays-on-main-high-ground"
              (and cc-wire-cmd
                   (let ([tp (sc2-raw-unit-command-target-pos cc-wire-cmd)])
                     (and (sc2-point2d? tp)
                          (<= (sc2-point2d-x tp) 43.5)
                          (= (sc2-grid-ref (sc2-game-info-terrain-height gi-wire)
                                           (inexact->exact (floor (sc2-point2d-x tp)))
                                           (inexact->exact (floor (sc2-point2d-y tp))))
                             96))))
              (format "wire-cmds=~s" wire-cmds))

  ;; (C8) Peaceful 1-base Terran (uncontested natural) STILL expands directly via `(expand nat-x nat-y)`!
  (define rt-t-peace (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-t-peace
    (step-layer2-economy!
     rt-t-peace
     (hash 'frame 2800
           'race 'Terran 'enemy-race 'Zerg
           'minerals 450 'gas 50
           'supply-used 22 'supply-cap 39 'supply-left 17
           'mineral-harvesters 18 'vespene-harvesters 3
           'base-x bx 'base-y by
           'natural-x nx 'natural-y ny
           'third-x 34.5 'third-y 70.5
           'enemy-x 160.5 'enemy-y 136.5
           'expansion-pads (list (cons nx ny) (cons 34.5 70.5))
           'geysers main-geysers
           'mineral-patches main-minerals
           'ally-buildings main-bldgs
           'ally-units (append (list (mk-u 7101 'marine 38.0 34.0 #:hp 45.0)
                                     (mk-u 7102 'marine 38.5 34.0 #:hp 45.0))
                               (mk-workers 'scv 20 7120 bx by))
           'enemy-units '()
           'enemy-buildings '())))
  (check-true "C8-peaceful-1base-terran-still-expands-directly-to-natural"
              (ormap (lambda (a)
                       (and (list? a) (= (length a) 3)
                            (eq? (first a) 'expand)
                            (<= (dist2d (second a) (third a) nx ny) 2.0)))
                     acts-t-peace)
              (format "acts=~s" acts-t-peace)))

(printf "-----------------------------------------------------------------\n")
(printf "RESULT: ~a/~a checks passed (~a failed)\n"
        (- total-checks failed-checks) total-checks failed-checks)
(printf "=================================================================\n")
(when (> failed-checks 0)
  (exit 1))
