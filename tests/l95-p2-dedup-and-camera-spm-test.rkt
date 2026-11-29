#lang racket/base

;; =============================================================================
;; `tests/l95-p2-dedup-and-camera-spm-test.rkt`
;; Verification for:
;;   Part A: O(1) Sub-Tile P2 Move/Attack Redundant Re-Issue Deduplication
;;           (`order-ledger-redundant-p2-reissue?` & `govern-sc2-wire-actions!`)
;;   Part B: Pro-Cadence Camera Fixation (`<= 6.0t` micro-pan suppression,
;;           `36f` routine / `16f` framing-crisis dwell, & `15:00` (`f=20160`)
;;           multi-front rotation sustaining `24..38` SPM with `0` cap drops)
;; =============================================================================

(require racket/list
         racket/math
         "../lib/sc2-game-constants.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/human-cortex.rkt"
         "../lib/sc2-protobuf-ws.rkt"
         "../lib/bot-runtime.rkt")

(define total-checks 0)
(define failed-checks 0)

(define (check-true label cond-val [detail ""])
  (set! total-checks (add1 total-checks))
  (unless cond-val
    (set! failed-checks (add1 failed-checks))
    (printf "  [FAIL] ~a ~a\n" label detail)))

(define (check-eqv label actual expected)
  (set! total-checks (add1 total-checks))
  (unless (equal? actual expected)
    (set! failed-checks (add1 failed-checks))
    (printf "  [FAIL] ~a: expected ~s, got ~s\n" label expected actual)))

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
                      #:fly? [fly? #f])
  (sc2-unit 1 alliance tag utype (if (= alliance 1) 1 (if (= alliance 4) 2 0))
            (sc2-point3d x y (if fly? 12.0 8.0)) 0.0 rad 1.0 0 #f #t #f
            hp hp 0.0 0.0 50.0 200.0 mins 0 fly? #f #f #t #f
            ords 0 '() asgn idl 0.0 0 0 0 0 '() 0 0))

(define (mk-wire-obs loop minerals vespene units [cam-pt #f])
  (sc2-observation loop
                   (sc2-player-common 1 minerals vespene 200 180 110 70 0 4 0 0)
                   units '() '()
                   (and cam-pt (sc2-point3d (car cam-pt) (cdr cam-pt) 0.0))
                   '() '() '() '() '() '()))

(printf "=================================================================\n")
(printf "SUITE: L95 O(1) P2 Sub-Tile Dedup & Pro-Cadence Multi-Front Camera\n")
(printf "=================================================================\n")

;; -----------------------------------------------------------------------------
;; 1. Part A.1: `order-ledger-redundant-p2-reissue?` O(1) Helper
;; -----------------------------------------------------------------------------
(printf "[1/3] Testing order-ledger-redundant-p2-reissue? O(1) helper...\n")
(let ()
  (define ol (make-order-ledger))
  (order-ledger-record-issued! ol 1001 'move 'move 50.0 50.0 100)
  (order-ledger-record-issued! ol 1002 'attack-unit 'attack #:target-id 9001 #:frame 100)

  ;; Sub-tile (< 0.75t: dx=0.4, dy=0.3 -> d^2=0.25 <= 0.5625) within <= 8f -> #t
  (check-true "ol-p2-subtile-move-100-to-104-redundant"
              (order-ledger-redundant-p2-reissue? ol 1001 16 0 50.4 50.3 104))
  (check-true "ol-p2-subtile-move-exact-8f-window-redundant"
              (order-ledger-redundant-p2-reissue? ol 1001 16 0 50.75 50.0 108))
  ;; > 8f window (dt=9) -> #f
  (check-true "ol-p2-move-after-8f-window-not-redundant"
              (not (order-ledger-redundant-p2-reissue? ol 1001 16 0 50.0 50.0 109)))
  ;; Same frame (dt=0) or loop=0 -> #f
  (check-true "ol-p2-same-frame-or-loop0-not-redundant"
              (and (not (order-ledger-redundant-p2-reissue? ol 1001 16 0 50.0 50.0 100))
                   (not (order-ledger-redundant-p2-reissue? ol 1001 16 0 50.0 50.0 0))))
  ;; > 0.75t kite step (dx=0.8 -> d^2=0.64 > 0.5625) -> #f
  (check-true "ol-p2-kite-over-075t-not-redundant"
              (not (order-ledger-redundant-p2-reissue? ol 1001 16 0 50.8 50.0 104)))
  ;; Target-tag match vs target-tag switch vs ability switch vs non-P2 ability
  (check-true "ol-p2-target-tag-same-redundant-switch-not"
              (and (order-ledger-redundant-p2-reissue? ol 1002 23 9001 #f #f 104)
                   (not (order-ledger-redundant-p2-reissue? ol 1002 23 9002 #f #f 104))
                   (not (order-ledger-redundant-p2-reissue? ol 1001 23 0 50.0 50.0 104))
                   (not (order-ledger-redundant-p2-reissue? ol 1001 18 0 50.0 50.0 104)))))

;; -----------------------------------------------------------------------------
;; 2. Part A.2: Wire Governor O(1) Sub-Tile P2 Dedup, Kite, Switch & Cap-Drop Retry
;; -----------------------------------------------------------------------------
(printf "[2/3] Testing govern-sc2-wire-actions! P2 sub-tile coalescing, kite, switch & retry...\n")
(let ()
  ;; (a) < 0.75t P2 Move (16) and Attack (23) re-issues across loop 100 -> 104 -> 108
  ;;     coalesce to '() with 0 extra APM spend and 0 cap drops!
  (define gov (make-wire-apm-governor #:max-apm 760.0))
  (define out-100
    (govern-sc2-wire-actions!
     gov
     (list (sc2-raw-unit-command 16 (sc2-point2d 50.0 50.0) 0 '(2001 2002) #f)
           (sc2-raw-unit-command 23 (sc2-point2d 80.0 80.0) 0 '(2010) #f)
           (sc2-raw-unit-command 23 #f 9501 '(2020) #f))
     100))
  (define apm-at-100 (gov-rolling-apm-used gov))
  ;; Loop 104 (+4f <= 8f): < 0.75t jitter on 2001/2002 (0.5t), < 0.75t on 2010 (0.6t), same target 9501 on 2020
  (define out-104
    (govern-sc2-wire-actions!
     gov
     (list (sc2-raw-unit-command 16 (sc2-point2d 50.3 50.4) 0 '(2001 2002) #f)
           (sc2-raw-unit-command 23 (sc2-point2d 80.6 80.0) 0 '(2010) #f)
           (sc2-raw-unit-command 23 #f 9501 '(2020) #f))
     104))
  (define apm-at-104 (gov-rolling-apm-used gov))
  ;; Loop 108 (+8f <= 8f from 100): still suppressed with 0 extra APM and 0 cap drops!
  (define out-108
    (govern-sc2-wire-actions!
     gov
     (list (sc2-raw-unit-command 16 (sc2-point2d 50.4 50.3) 0 '(2001 2002) #f))
     108))
  (define apm-at-108 (gov-rolling-apm-used gov))
  (define drops-a (hash-ref (get-wire-apm-drop-stats gov) 'total -1))

  (check-eqv "gov-p2-initial-100-emits-3-cmds" (length out-100) 3)
  (check-true "gov-p2-subtile-104-and-108-coalesced-zero-apm-zero-drops"
              (and (null? out-104)
                   (null? out-108)
                   (= apm-at-104 apm-at-100)
                   (= apm-at-108 apm-at-100)
                   (= drops-a 0))
              (format "out104=~a out108=~a apm100=~a apm104=~a drops=~a"
                      out-104 out-108 apm-at-100 apm-at-104 drops-a))

  ;; (b) Partial tag pruning: 2001 & 2002 emitted at 200; at 204 squad (2001 2002 2003) -> ONLY '(2003) emits!
  (void (govern-sc2-wire-actions!
         gov
         (list (sc2-raw-unit-command 16 (sc2-point2d 60.0 60.0) 0 '(2001 2002) #f))
         200))
  (define out-204-trim
    (govern-sc2-wire-actions!
     gov
     (list (sc2-raw-unit-command 16 (sc2-point2d 60.2 60.2) 0 '(2001 2002 2003) #f))
     204))
  (check-true "gov-p2-partial-squad-prunes-redundant-tags-keeps-fresh-tag"
              (and (= (length out-204-trim) 1)
                   (equal? (sc2-raw-unit-command-unit-tags (first out-204-trim)) '(2003))))

  ;; (c) > 0.75t kite step (0.8t > 0.75t, even when <= 1.5t and with live _obs!) & target-tag switch pass immediately!
  (define gov-kite (make-wire-apm-governor #:max-apm 760.0))
  (define u-stalker
    (mk-wire-unit 3001 74 1 50.0 50.0
                  #:orders (list (sc2-unit-order 16 (sc2-point3d 50.0 50.0 8.0) 0 0.0))))
  (define obs-300 (mk-wire-obs 300 200 100 (list u-stalker)))
  (define obs-304 (mk-wire-obs 304 200 100 (list u-stalker)))
  (void (govern-sc2-wire-actions!
         gov-kite
         (list (sc2-raw-unit-command 16 (sc2-point2d 52.0 50.0) 0 '(3001) #f)
               (sc2-raw-unit-command 23 #f 9601 '(3002) #f))
         300 obs-300))
  ;; At 304 (+4f): 3001 kites 0.85t to (52.85, 50.0) (> 0.75t!) and 3002 switches target 9601 -> 9602
  (define out-304-kite
    (govern-sc2-wire-actions!
     gov-kite
     (list (sc2-raw-unit-command 16 (sc2-point2d 52.85 50.0) 0 '(3001) #f)
           (sc2-raw-unit-command 23 #f 9602 '(3002) #f))
     304 obs-304))
  (check-eqv "gov-p2-kite-step-over-075t-and-target-switch-pass-immediately"
             (length out-304-kite) 2)

  ;; (d) Issuing any other ability (Stim 380 / Blink 1442 / Hold 18) overwrites last-p2-unit-cmd immediately
  ;;     so re-issuing the prior move coord 2 frames later has ZERO added latency!
  (void (govern-sc2-wire-actions!
         gov-kite
         (list (sc2-raw-unit-command 16 (sc2-point2d 70.0 70.0) 0 '(3010) #f))
         400))
  (void (govern-sc2-wire-actions!
         gov-kite
         (list (sc2-raw-unit-command 380 #f 0 '(3010) #f))
         402))
  (define out-404-after-stim
    (govern-sc2-wire-actions!
     gov-kite
     (list (sc2-raw-unit-command 16 (sc2-point2d 70.0 70.0) 0 '(3010) #f))
     404))
  (check-eqv "gov-p2-other-ability-overwrites-immediately-zero-latency"
             (length out-404-after-stim) 1)

  ;; (e) Dropped command retry: if Stage 2 drops a P2 command due to empty damper/cap at loop 500,
  ;;     it is NOT recorded in last-p2-unit-cmd, so its retry on the next frame (504) succeeds!
  (define gov-retry (make-wire-apm-governor #:target-apm 300.0 #:hard-cap-apm 760.0 #:burst-capacity 2.0))
  ;; Loop 500: P1 train (560, V=2000) consumes the 2.0 burst tokens; P2 attack (23 on 3050) is dropped by damper!
  (define out-500
    (govern-sc2-wire-actions!
     gov-retry
     (list (sc2-raw-unit-command 560 #f 0 '(3049) #f)
           (sc2-raw-unit-command 23 (sc2-point2d 90.0 90.0) 0 '(3050) #f))
     500))
  ;; Refill tokens by advancing 10 loops? Wait: test retry within <= 8f (at 508, +8f <= 8f!):
  ;; With target-apm=300: 8 * (300/1344) = 1.785; use target-apm=400 -> 8 * (400/1344) = 2.38 >= 2.0 tokens at +6f (506)!
  (define gov-retry2 (make-wire-apm-governor #:target-apm 450.0 #:hard-cap-apm 760.0 #:burst-capacity 2.0))
  (define out-500b
    (govern-sc2-wire-actions!
     gov-retry2
     (list (sc2-raw-unit-command 560 #f 0 '(3049) #f)
           (sc2-raw-unit-command 23 (sc2-point2d 90.0 90.0) 0 '(3050) #f))
     500))
  ;; At 506 (+6f <= 8f! tokens refilled: 6 * 450 / 1344 = 2.008 >= 2.0):
  ;; If 3050 had been recorded when dropped at 500, 506 (+6f <= 8f) would suppress it!
  (define out-506b
    (govern-sc2-wire-actions!
     gov-retry2
     (list (sc2-raw-unit-command 23 (sc2-point2d 90.0 90.0) 0 '(3050) #f))
     506))
  (check-true "gov-p2-dropped-cmd-at-500-not-recorded-and-retries-at-506"
              (and (= (length out-500) 1)
                   (= (length out-500b) 1)
                   (= (sc2-raw-unit-command-ability-id (first out-500b)) 560)
                   (= (length out-506b) 1)
                   (= (sc2-raw-unit-command-ability-id (first out-506b)) 23)
                   (equal? (sc2-raw-unit-command-unit-tags (first out-506b)) '(3050))))

  ;; (f) Fixed-loop (same loop=600) and loop=0 calls are 100% unaffected
  (define gov-fixed (make-wire-apm-governor #:max-apm 760.0))
  (define f0-a (govern-sc2-wire-actions! gov-fixed (list (sc2-raw-unit-command 16 (sc2-point2d 40.0 40.0) 0 '(3099) #f)) 0))
  (define f0-b (govern-sc2-wire-actions! gov-fixed (list (sc2-raw-unit-command 16 (sc2-point2d 40.0 40.0) 0 '(3099) #f)) 0))
  (define f600-a (govern-sc2-wire-actions! gov-fixed (list (sc2-raw-unit-command 16 (sc2-point2d 40.0 40.0) 0 '(3099) #f)) 600))
  (define f600-b (govern-sc2-wire-actions! gov-fixed (list (sc2-raw-unit-command 16 (sc2-point2d 40.0 40.0) 0 '(3099) #f)) 600))
  (check-true "gov-p2-loop0-and-same-frame-unaffected"
              (and (= (length f0-a) 1) (= (length f0-b) 1)
                   (= (length f600-a) 1) (= (length f600-b) 1))))

;; -----------------------------------------------------------------------------
;; 3. Part B: Pro-Cadence Camera (`<= 6.0t` Micro-Pan Suppression, `36f` / `16f`
;;            Dwell, & `15:00` (`f=20160`) Multi-Front Rotation at `24..38` SPM)
;; -----------------------------------------------------------------------------
(printf "[3/3] Testing <6.0t camera suppression, 36f/16f dwell & 15:00 (f=20160) 24..38 SPM rotation...\n")
(let ()
  (define gov-cam (make-wire-apm-governor #:max-apm 760.0))
  ;; Initial camera move at loop 1000 -> (40.0, 40.0)
  (define c0
    (govern-sc2-wire-actions!
     gov-cam
     (list (sc2-raw-camera-move 40.0 40.0 0.0))
     1000))
  (define apm-c0 (gov-rolling-apm-used gov-cam))

  ;; (a) <= 6.0t micro-pan jitter (0.0t same-base & 5.5t & exact 6.0t) even at +50f (>= 36f) -> SUPPRESSED, 0 APM, 0 drops!
  (define c-jitter-0
    (govern-sc2-wire-actions! gov-cam (list (sc2-raw-camera-move 40.0 40.0 0.0)) 1050))
  (define c-jitter-55
    (govern-sc2-wire-actions! gov-cam (list (sc2-raw-camera-move 44.0 43.5 0.0)) 1060))
  (define c-jitter-60
    (govern-sc2-wire-actions! gov-cam (list (sc2-raw-camera-move 46.0 40.0 0.0)) 1070))
  (define apm-after-jitter (gov-rolling-apm-used gov-cam))
  (define drops-after-jitter (hash-ref (get-wire-apm-drop-stats gov-cam) 'total -1))

  (check-eqv "cam-initial-emits" (length c0) 1)
  (check-true "cam-le-6t-jitter-suppressed-zero-apm-zero-drops"
              (and (null? c-jitter-0)
                   (null? c-jitter-55)
                   (null? c-jitter-60)
                   (= apm-after-jitter apm-c0)
                   (= drops-after-jitter 0)))

  ;; (b) > 6.0t jump at +1072 (>= 36f from 1000): (46.5, 40.0) = 6.5t > 6.0t -> EMITS!
  ;;     Then non-urgent jump (> 6.0t) at +20f (1092) and +32f (1104) -> BLOCKED (< 36f dwell)!
  ;;     At +36f (1108) -> ALLOWED!
  (define c-jump-ok
    (govern-sc2-wire-actions! gov-cam (list (sc2-raw-camera-move 46.5 40.0 0.0)) 1072))
  (define c-dwell-20
    (govern-sc2-wire-actions! gov-cam (list (sc2-raw-camera-move 100.0 100.0 0.0)) 1092))
  (define c-dwell-32
    (govern-sc2-wire-actions! gov-cam (list (sc2-raw-camera-move 100.0 100.0 0.0)) 1104))
  (define c-dwell-36
    (govern-sc2-wire-actions! gov-cam (list (sc2-raw-camera-move 100.0 100.0 0.0)) 1108))
  (check-true "cam-36f-minimum-dwell-enforced-on-non-urgent-jumps"
              (and (= (length c-jump-ok) 1)
                   (null? c-dwell-20)
                   (null? c-dwell-32)
                   (= (length c-dwell-36) 1)
                   (= (hash-ref (get-wire-apm-drop-stats gov-cam) 'total -1) 0)))

  ;; (c) Urgent framing-camera-cmd? / crisis jump (> 6.0t): blocked at +12f (< 16f), allowed at +16f!
  (define fcam-12 (mark-framing-camera-cmd! (sc2-raw-camera-move 32.5 32.5 0.0) 95.0))
  (define fcam-16 (mark-framing-camera-cmd! (sc2-raw-camera-move 32.5 32.5 0.0) 95.0))
  (define uc-frame (sc2-raw-unit-command 23 (sc2-point2d 34.0 34.0) 0 '(4501) #f))
  (define c-fcam-12
    (govern-sc2-wire-actions! gov-cam (list fcam-12 uc-frame) 1120))
  (define c-fcam-16
    (govern-sc2-wire-actions! gov-cam (list fcam-16 (sc2-raw-unit-command 23 (sc2-point2d 36.0 36.0) 0 '(4502) #f)) 1124))
  (check-true "cam-framing-jump-enforces-16f-dwell"
              (and (not (ormap sc2-raw-camera-move? c-fcam-12))
                   (ormap sc2-raw-camera-move? c-fcam-16)))

  ;; (d) Late-game 15:00 (`f = 20160`) Multi-Front Target Extraction:
  ;;     Main (mined out: ideal=0, assigned=0), Natural (mined out: ideal=0, assigned=0),
  ;;     3rd (mining: ideal=8, assigned=8), 4th newest outer mining TH at (32.5, 108.5) (ideal=16, assigned=14),
  ;;     Active Army Front near (116.0, 114.0), Active Harass Squad (Mutalisks) at (152.0, 42.0)!
  (define hc-late (make-human-cortex #:profile 'Serral #:cam-x 32.5 #:cam-y 32.5))
  (define late-bldgs
    (list (hash 'id 101 'type 'hive     'x 32.5 'y 32.5  'hp 2500.0 'ideal-harvesters 0  'assigned-harvesters 0)
          (hash 'id 102 'type 'hatchery 'x 60.5 'y 32.5  'hp 1500.0 'ideal-harvesters 0  'assigned-harvesters 0)
          (hash 'id 103 'type 'hatchery 'x 32.5 'y 68.5  'hp 1500.0 'ideal-harvesters 8  'assigned-harvesters 8)
          (hash 'id 104 'type 'hatchery 'x 32.5 'y 108.5 'hp 1500.0 'ideal-harvesters 16 'assigned-harvesters 14)))
  (define late-units
    (append
     (for/list ([i (in-range 12)])
       (hash 'id (+ 5000 i) 'type 'roach 'x (+ 112.0 (* 0.5 (modulo i 4))) 'y (+ 112.0 (* 0.5 (quotient i 4))) 'hp 145.0))
     (list (hash 'id 5101 'type 'mutalisk 'x 152.0 'y 42.0 'hp 120.0)
           (hash 'id 5102 'type 'mutalisk 'x 153.0 'y 42.5 'hp 120.0))))
  (define late-enemies
    (list (hash 'id 8001 'type 'marine 'x 120.0 'y 116.0 'hp 45.0)
          (hash 'id 8002 'type 'siege-tank-sieged 'x 124.0 'y 118.0 'hp 175.0)))
  (define late-obs-base
    (hash 'frame 20160
          'race 'Zerg
          'enemy-race 'Terran
          'mineral-harvesters 22
          'vespene-harvesters 12
          'base-x 32.5 'base-y 32.5
          'natural-x 60.5 'natural-y 32.5
          'third-x 32.5 'third-y 68.5
          'enemy-x 160.5 'enemy-y 160.5
          'enemy-expand-x 148.0 'enemy-expand-y 132.0
          'ally-buildings late-bldgs
          'ally-units late-units
          'enemy-units late-enemies))

  (define late-targets (cortex-select-late-game-fixation-targets hc-late late-obs-base))
  (define th-target (assoc 'outer-mining-townhall late-targets))
  (define army-target (assoc 'active-army-front late-targets))
  (define harass-target (assoc 'active-harass-squad late-targets))
  (check-true "late-targets-has-all-3-distinct-fronts-and-picks-newest-outer-mining-th"
              (and (= (length late-targets) 3)
                   army-target
                   th-target
                   harass-target
                   (<= (abs (- (second th-target) 32.5)) 0.1)
                   (<= (abs (- (third th-target) 108.5)) 0.1)
                   (<= (abs (- (second harass-target) 152.0)) 2.0)
                   (<= (abs (- (third harass-target) 42.0)) 2.0)))

  ;; (e) Simulate 1.00 full Faster SC2 minute at 15:00 (`f = 20160 .. 21500`, 336 steps x 4 frames)
  ;;     through human-cortex -> translate-bot-actions->sc2-raw-commands -> govern-sc2-wire-actions!
  ;;     under continuous 200-supply P2 combat micro + <6.0t camera jitter!
  (define gov-15m (make-wire-apm-governor #:max-apm 760.0))
  (define wire-ths
    (list (mk-wire-unit 101 101 1 32.5 32.5  #:hp 2500.0 #:rad 2.75)
          (mk-wire-unit 102 86  1 60.5 32.5  #:hp 1500.0 #:rad 2.75)
          (mk-wire-unit 103 86  1 32.5 68.5  #:hp 1500.0 #:rad 2.75 #:assigned 8  #:ideal 8)
          (mk-wire-unit 104 86  1 32.5 108.5 #:hp 1500.0 #:rad 2.75 #:assigned 14 #:ideal 16)))
  (define wire-roaches
    (for/list ([i (in-range 12)])
      (mk-wire-unit (+ 5000 i) 110 1 (+ 112.0 (* 0.5 (modulo i 4))) (+ 112.0 (* 0.5 (quotient i 4))) #:hp 145.0)))
  (define wire-mutas
    (list (mk-wire-unit 5101 108 1 152.0 42.0 #:hp 120.0 #:fly? #t)
          (mk-wire-unit 5102 108 1 153.0 42.5 #:hp 120.0 #:fly? #t)))
  (define wire-enemies
    (list (mk-wire-unit 8001 48 4 120.0 116.0 #:hp 45.0)
          (mk-wire-unit 8002 32 4 124.0 118.0 #:hp 175.0)))
  (define wire-units-all (append wire-ths wire-roaches wire-mutas wire-enemies))

  (define emitted-cam-pts '())
  (define emitted-cam-frames '())
  (define cur-sim-cam (cons 32.5 32.5))
  (for ([step (in-range 336)])
    (define f (+ 20160 (* step 4)))
    (define obs-f (hash-set late-obs-base 'frame f))
    (define bmark-acts (cortex-sync-camera-bookmarks! hc-late obs-f))
    ;; Inject <6.0t camera jitter + repeated P2 sub-tile micro every 4 frames alongside occasional real kite shifts
    (define jitter-act (list 'move-camera (+ (car cur-sim-cam) 2.5) (+ (cdr cur-sim-cam) 2.0)))
    (define-values (cortex-acc _cdrop)
      (cortex-filter-actions! hc-late (append bmark-acts (list jitter-act))))
    (define raw-wire
      (append
       (translate-bot-actions->sc2-raw-commands cortex-acc (mk-wire-obs f 800 400 wire-units-all cur-sim-cam))
       ;; Also inject 12-unit P2 squad re-issuing sub-tile (< 0.75t) attack-pos every 4 frames
       (list (sc2-raw-unit-command 23
                                   (sc2-point2d (+ 120.0 (* 0.2 (modulo step 3)))
                                                (+ 116.0 (* 0.2 (modulo step 2))))
                                   0
                                   (for/list ([i (in-range 12)]) (+ 5000 i))
                                   #f))))
    (define gov-out
      (govern-sc2-wire-actions! gov-15m raw-wire f (mk-wire-obs f 800 400 wire-units-all cur-sim-cam)))
    (for ([c (in-list gov-out)] #:when (sc2-raw-camera-move? c))
      (define pt (cons (sc2-raw-camera-move-x c) (sc2-raw-camera-move-y c)))
      (set! cur-sim-cam pt)
      (set! emitted-cam-pts (cons pt emitted-cam-pts))
      (set! emitted-cam-frames (cons f emitted-cam-frames))))

  (define spm-15m (length emitted-cam-pts))
  (define chron-frames (reverse emitted-cam-frames))
  (define min-cam-gap
    (if (or (null? chron-frames) (null? (cdr chron-frames)))
        999
        (for/fold ([mg 999]) ([f1 (in-list chron-frames)] [f2 (in-list (cdr chron-frames))])
          (min mg (- f2 f1)))))
  (define near-army-cnt
    (count (lambda (p) (< (sqrt (+ (sqr (- (car p) 116.0)) (sqr (- (cdr p) 114.0)))) 14.0)) emitted-cam-pts))
  (define near-outer-th-cnt
    (count (lambda (p) (< (sqrt (+ (sqr (- (car p) 32.5)) (sqr (- (cdr p) 108.5)))) 8.0)) emitted-cam-pts))
  (define near-harass-cnt
    (count (lambda (p) (< (sqrt (+ (sqr (- (car p) 152.0)) (sqr (- (cdr p) 42.0)))) 14.0)) emitted-cam-pts))
  (define st-15m (get-wire-apm-drop-stats gov-15m))
  (define cam-drops-15m (hash-ref (hash-ref st-15m 'by_ability) 'camera 0))
  (define total-drops-15m (hash-ref st-15m 'total 0))

  (check-true (format "cam-15min-spm-in-pro-24-to-38-band (spm=~a)" spm-15m)
              (and (>= spm-15m 24) (<= spm-15m 38)))
  (check-true (format "cam-15min-min-dwell-ge-36-frames (min_gap=~a)" min-cam-gap)
              (>= min-cam-gap 36))
  (check-true (format "cam-15min-rotates-all-3-fronts (army=~a th4=~a harass=~a)"
                      near-army-cnt near-outer-th-cnt near-harass-cnt)
              (and (>= near-army-cnt 8)
                   (>= near-outer-th-cnt 8)
                   (>= near-harass-cnt 8)))
  (check-true (format "cam-15min-zero-cap-drops (cam_drops=~a total_drops=~a)"
                      cam-drops-15m total-drops-15m)
              (and (= cam-drops-15m 0)
                   (= total-drops-15m 0)))

  ;; (f) Full end-to-end `step-live-bot-runtime!` across 15:00 -> 16:00 (`f = 20160 .. 21500`, 8f live steps)
  ;;     verifies runtime integration maintains 24..38 SPM and multi-front rotation!
  (define rt-e2e (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define gov-e2e (make-wire-apm-governor #:max-apm 760.0))
  (define e2e-cam-pts '())
  (define e2e-cur-cam (cons 32.5 32.5))
  (define e2e-obs-base
    (hash-set* late-obs-base
               'minerals 20
               'vespene 10
               'supply-used 200
               'supply-cap 200
               'ally-buildings
               (append late-bldgs
                       (list (hash 'id 105 'type 'spawning-pool 'x 28.5 'y 28.5 'hp 1000.0)
                             (hash 'id 106 'type 'roach-warren  'x 25.5 'y 28.5 'hp 850.0)
                             (hash 'id 107 'type 'spire         'x 25.5 'y 32.5 'hp 850.0)))))
  (define active-ords-ht (make-hasheqv))
  (define (build-latched-wire-units)
    (for/list ([u (in-list wire-units-all)])
      (define ords (hash-ref active-ords-ht (sc2-unit-tag u) #f))
      (if ords
          (struct-copy sc2-unit u [orders ords])
          u)))
  (for ([step (in-range 168)])
    (define f (+ 20160 (* step 8)))
    (define obs-rt (hash-set e2e-obs-base 'frame f))
    (define step-res (step-live-bot-runtime! rt-e2e obs-rt))
    (define w-obs (mk-wire-obs f 20 10 (build-latched-wire-units) e2e-cur-cam))
    (define raw-e2e
      (translate-bot-actions->sc2-raw-commands (hash-ref step-res 'actions '()) w-obs))
    (define gov-out (govern-sc2-wire-actions! gov-e2e raw-e2e f w-obs))
    (for ([c (in-list gov-out)])
      (cond
        [(sc2-raw-camera-move? c)
         (define pt (cons (sc2-raw-camera-move-x c) (sc2-raw-camera-move-y c)))
         (set! e2e-cur-cam pt)
         (set! e2e-cam-pts (cons pt e2e-cam-pts))]
        [(sc2-raw-unit-command? c)
         (define tp (sc2-raw-unit-command-target-pos c))
         (define p3 (and tp (sc2-point3d (sc2-point2d-x tp) (sc2-point2d-y tp) 8.0)))
         (define uo (list (sc2-unit-order (sc2-raw-unit-command-ability-id c)
                                          p3
                                          (sc2-raw-unit-command-target-unit-tag c)
                                          0.0)))
         (for ([t (in-list (sc2-raw-unit-command-unit-tags c))])
           (hash-set! active-ords-ht t uo))])))
  (define e2e-spm (length e2e-cam-pts))
  (define e2e-distinct
    (length (remove-duplicates
             (map (lambda (p) (cons (round (/ (car p) 10.0)) (round (/ (cdr p) 10.0))))
                  e2e-cam-pts))))
  (define e2e-st (get-wire-apm-drop-stats gov-e2e))
  (define e2e-cam-drops
    (hash-ref (hash-ref e2e-st 'by_ability) 'camera 0))
  (check-true (format "e2e-runtime-15min-spm-24-to-38-and-multifront (spm=~a zones=~a drops=~a)"
                      e2e-spm e2e-distinct e2e-cam-drops)
              (and (>= e2e-spm 24)
                   (<= e2e-spm 38)
                   (>= e2e-distinct 3)
                   (= e2e-cam-drops 0))
              (format "used=~a st=~s" (gov-rolling-apm-used gov-e2e) e2e-st)))

(printf "-----------------------------------------------------------------\n")
(printf "L95 P2 Sub-Tile Dedup & Camera SPM Checks: ~a/~a passed (~a failed)\n"
        (- total-checks failed-checks)
        total-checks
        failed-checks)
(printf "=================================================================\n")

(when (> failed-checks 0)
  (exit 1))
