#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/tactics/worker-retreat.rkt"
         "../lib/tactics/mineral-line-defense.rkt"
         "../lib/perception/frame-perception.rkt")

;; Acropolis base layout from df22d673. Worker locations and health are
;; synthetic. The ten defenders were released while looking at the natural.
(define (at id type x y hp)
  (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp))
(define patches
  (for*/list ([a '(0 1)] [i (in-range 8)])
    (hash-set (at (+ 800 (* 10 a) i) 'mineral-field (if (zero? a) 32.0 25.0)
                  (+ (if (zero? a) 140.0 110.0) i) 1500) 'mineral-contents 1500)))
(define (exercise loc cam bound?)
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define (at-main? id) (or (eq? loc 'main) (and (eq? loc 'mixed) (< id 105))))
  (define workers
    (for/list ([i (in-range 10)])
      (define home? (at-main? (+ 100 i)))
      (hash-set* (at (+ 100 i) 'drone (+ (if home? 32.0 27.0) (* 0.35 i)) (if home? 146.0 114.0) 32)
                 'order-ability-id 16)))
  (define (tick frame)
    (define obs
      (hash 'frame frame 'race 'Zerg 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
            'base-x 33.5 'base-y 138.5 'natural-x 31.5 'natural-y 113.5
            'enemy-x 142.5 'enemy-y 33.5 'map-width 196 'map-height 196
            'minerals 10 'gas 0 'supply-used 14 'supply-cap 36
            'mineral-patches patches 'neutral-units patches
            'ally-buildings (list (at 1 'hatchery 33.5 138.5 1500) (at 2 'hatchery 31.5 113.5 1500)
                                  (at 3 'spawning-pool 30.0 134.0 1000))
            'ally-units workers 'enemy-units '()))
    (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
  (tick 3681)
  (define ctrl (rt-attention-controller rt))
  (reset-human-attention-controller! ctrl #:initial-cam-x 30.0 #:initial-cam-y (if (eq? cam 'main) 143.0 108.8))
  (define tags (map (lambda (w) (hash-ref w 'id)) workers))
  (when bound? (attention-controller-bind-control-group! ctrl 3 tags #:append? #f))
  (hash-set! (rt-l2-scratch rt) 'v2-sticky-def-worker-tags tags)
  (define confirmed (make-hasheqv))
  (for ([f (in-range 3721 3781 4)] #:break (= (hash-count confirmed) (length tags)))
    (define step (hash-ref (tick f) 'fairplay-step-result))
    (define pending (hash-ref (rt-l2-scratch rt) 'v2-released-def-gather-ht))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands step))]
          #:when (= (fairplay-unit-cmd-ability-id c) 3666))
      (for ([id (in-list (fairplay-unit-cmd-unit-tags c))] #:when (member id tags))
        (define y (fairplay-unit-cmd-target-y c))
        (check-equal? (> y 126.0) (at-main? id) (format "worker ~a at loop ~a" id f))
        (hash-set! confirmed id #t)))
    (for ([id (in-list tags)])
      (check-equal? (hash-has-key? pending id) (not (hash-has-key? confirmed id)))))
  (check-equal? (sort (hash-keys confirmed) <) tags))

(for* ([loc '(main natural mixed)] [cam '(main natural)] [bound? '(#t #f)])
  (test-case (format "Resume at ~a with camera at ~a and group binding ~a" loc cam bound?)
    (exercise loc cam bound?)))

(test-case "A blocked local route can reopen without a transfer"
  (define w (at 100 'drone 33.0 138.0 25))
  (define main (at 1 'hatchery 33.5 138.5 1500))
  (define natural (at 2 'hatchery 31.5 113.5 1500))
  (define local (at 800 'mineral-field 33.0 144.0 1500))
  (define remote (at 801 'mineral-field 26.0 114.0 1500))
  (define (respond enemies)
    (define fp (build-frame-perception 3721 (list w) (list main natural) enemies '() #:race 'Zerg))
    (define-values (orders focus)
      (released-worker-orders fp '(100) '(100) '((33.5 . 138.5) (31.5 . 113.5))
                              (list remote local) (lambda (x y) 'base-1)
                              33.0 141.0 in-fairplay-viewport?))
    (map mld-intent-spec-target-unit-tag orders))
  (define threat (list (at 99 'zergling 33.0 141.0 35)))
  (check-equal? (respond threat) '())
  (check-equal? (respond '()) '(800))
  (check-equal? (respond threat) '()))

(test-case "A last-base return waits for a clear approach after an escape"
  ;; In 0b4554ff a Marine was at (173,74) one loop before two escaping
  ;; Probes were sent to (175,70.5). The worker position is synthetic.
  (define hall (at 1 'nexus 175.5 76.5 1000))
  (define miner (at 100 'probe 178.0 73.0 20))
  (define patch (at 800 'mineral-field 175.0 70.5 1500))
  (define away (at 801 'mineral-field 182.0 72.5 1500))
  (define (orders threats options)
    (define fp (build-frame-perception 6721 (list miner) (list hall) threats '() #:race 'Protoss))
    (define-values (intents _)
      (released-worker-orders fp '(100) '(100) '((175.5 . 76.5))
                              options (lambda (x y) 'base-1)
                              179.0 74.0 in-fairplay-viewport?))
    (map mld-intent-spec-target-unit-tag intents))
  (for ([type '(marine banshee)])
    (define threat (list (at 99 type 173.0 74.0 45)))
    (check-equal? (orders threat (list patch)) '())
    (check-equal? (orders threat (list patch away)) '(801)))
  (check-equal? (orders '() (list patch)) '(800)))

(test-case "The last Nexus can resume a pending return when the Marine leaves"
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define miner (hash-set* (at 100 'probe 178.0 73.0 20)
                           'shield 20 'max-shield 20 'order-ability-id 16
                           'order-target-x 184.0 'order-target-y 70.0))
  (define patch (hash-set (at 800 'mineral-field 175.0 70.5 1500) 'mineral-contents 1500))
  (define (tick frame threats)
    (define obs
      (hash 'frame frame 'race 'Protoss 'enemy-race 'Terran
            'base-x 175.5 'base-y 76.5 'natural-x 149.5 'natural-y 74.5
            'enemy-x 35.5 'enemy-y 156.5 'map-width 224 'map-height 224
            'minerals 10 'gas 0 'supply-used 12 'supply-cap 15
            'mineral-patches (list patch) 'neutral-units (list patch)
            'ally-buildings (list (at 1 'nexus 175.5 76.5 1000))
            'ally-units (list miner) 'enemy-units threats))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (for/or ([c (in-list (fairplay-step-result-wire-unit-commands step))])
      (and (= (fairplay-unit-cmd-ability-id c) 3666)
           (memv 100 (fairplay-unit-cmd-unit-tags c)))))
  (tick 6681 '())
  (define pending (hash-ref (rt-l2-scratch rt) 'v2-released-def-gather-ht))
  (hash-set! pending 100 6681)
  (define threat (list (at 99 'marine 173.0 74.0 45)))
  (for ([f (in-range 6685 6741 4)]) (check-false (tick f threat)))
  (check-true (hash-has-key? pending 100))
  (check-not-false (for/or ([f (in-range 6741 6837 4)]) (tick f '())))
  (check-false (hash-has-key? pending 100)))

(test-case "A Zergling blocking one worker does not keep a nearby miner idle"
  (define units (list (at 100 'drone 33.0 138.0 25) (at 101 'drone 33.0 145.0 24)))
  (define fp
    (build-frame-perception 3721 units
                            (list (at 1 'hatchery 33.5 138.5 1500) (at 2 'hatchery 31.5 113.5 1500))
                            (list (at 99 'zergling 33.0 141.0 35)) '() #:race 'Zerg))
  (define-values (orders focus)
    (released-worker-orders fp '(100 101) '(100 101) '((33.5 . 138.5) (31.5 . 113.5))
                            (list (at 800 'mineral-field 33.0 144.0 1500))
                            (lambda (x y) 'base-1) 33.0 141.0 in-fairplay-viewport?))
  (check-equal? (append-map mld-intent-spec-unit-tags orders) '(101)))

(test-case "After a wall defense at one base, bring the SCVs and minerals into view"
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash-set (at (+ 800 i) 'mineral-field 59.0 (+ 61.5 i) 1500) 'mineral-contents 1500)))
  (define returning '(112 113))
  (define recalled (make-hasheqv))
  (define (tick frame)
    (define miners
      (for/list ([id (in-range 100 115)])
        (if (and (> frame 1192) (memv id returning) (not (hash-ref recalled id #f)))
            (hash-set* (at id 'scv 80.0 73.0 45) 'order-ability-id 23
                       'order-target-x 80.0 'order-target-y 73.0)
            (hash-set* (at id 'scv 61.0 65.0 45) 'order-ability-id 3666
                       'order-target-id (+ 800 (modulo id 8))))))
    (define obs
      (hash 'frame frame 'race 'Terran 'enemy-race 'Protoss
            'base-x 65.0 'base-y 65.0 'enemy-x 125.0 'enemy-y 130.0
            'natural-x 91.0 'natural-y 61.0 'map-width 160 'map-height 160
            'minerals 10 'gas 0 'supply-used 15 'supply-cap 23
            'mineral-patches minerals 'neutral-units minerals
            'ally-buildings (list (at 188 'command-center 65.0 65.0 1500))
            'ally-units miners 'enemy-units '()))
    (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
  (tick 1192)
  (reset-human-attention-controller! (rt-attention-controller rt)
                                     #:initial-cam-x 80.0 #:initial-cam-y 73.0)
  (hash-set! (rt-l2-scratch rt) 'v2-sticky-def-worker-tags returning)
  (for ([f (in-range 1196 1256 4)] #:break (= 2 (hash-count recalled)))
    (define step (tick f))
    (for* ([c (in-list (fairplay-step-result-wire-unit-commands step))]
           #:when (= (fairplay-unit-cmd-ability-id c) 3666)
           [tag (in-list (fairplay-unit-cmd-unit-tags c))]
           #:when (memv tag returning))
      (check-true (<= 800 (fairplay-unit-cmd-target-unit-tag c) 807))
      (hash-set! recalled tag #t)))
  (check-equal? (sort (hash-keys recalled) <) returning))

(test-case "Only return a hurt miner to a patch with a survivable deposit trip"
  (define (orders enemies patches [health 2] [ability 16])
    (define fp
      (build-frame-perception
       3721 (list (hash-set* (at 100 'drone 43.0 40.0 40) 'hp health 'order-ability-id ability)
                  (hash-set (at 101 'drone 43.0 40.5 40) 'order-ability-id 16))
       (list (at 1 'hatchery 40.0 40.0 1500)) enemies '() #:race 'Zerg))
    (define-values (cmds focus)
      (released-worker-orders fp '(100 101) '(100 101) '((40.0 . 40.0))
                              patches (lambda (x y) 'base-1) 44.0 42.0 in-fairplay-viewport?))
    (for*/hash ([c (in-list cmds)] [tag (in-list (mld-intent-spec-unit-tags c))])
      (values tag (mld-intent-spec-target-unit-tag c))))
  (define near (at 800 'mineral-field 47.0 40.0 1500))
  (define far (at 801 'mineral-field 43.0 46.0 1500))
  (define guard (list (at 99 'stalker 37.0 36.0 160)))
  (check-equal? (orders guard (list near)) (hash 101 800))
  (define pair (cons (at 98 'stalker 36.0 39.0 160) guard))
  (check-equal? (orders guard (list near) 15) (hash 101 800 100 800))
  (check-equal? (orders pair (list near) 15) (hash 101 800))
  (check-equal? (orders guard (list near far)) (hash 101 800 100 801))
  ;; A delayed camera visit can find the same miner already stopped.
  (check-equal? (orders guard (list near far) 2 0) (hash 101 800 100 801))
  (check-equal? (orders guard (list near) 2 0) (hash 101 800))
  ;; A step closer puts the idle worker in range. Allow an emergency
  ;; mineral walk only if a safe round trip is unavailable.
  (define close (list (at 98 'stalker 37.5 36.0 160)))
  (check-equal? (orders close (list near) 2 0) (hash 101 800 100 800))
  (check-equal? (orders close (list near far) 2 0) (hash 101 800 100 801))
  (check-equal? (orders (append close guard) (list near) 2 0) (hash 101 800))
  (check-equal? (orders '() (list near)) (hash 100 800 101 800)))

(test-case "Seeing a shooter again at a route corner does not add a second volley"
  (define miner (at 100 'drone 43.0 40.0 15))
  (define fp
    (build-frame-perception 3721 (list miner) '()
                            (list (at 98 'stalker 36.0 39.0 160)
                                  (at 99 'stalker 37.0 36.0 160))
                            '() #:race 'Zerg))
  (define (shooter x y)
    (fp-grid-nearest (frame-perception-enemy-ground-grid fp) x y 1.0))
  (define lethal? (make-worker-volley-check miner))
  (check-false (lethal? (shooter 36.0 39.0)))
  (check-false (lethal? (shooter 36.0 39.0)))
  (check-true (lethal? (shooter 37.0 36.0))))

(test-case "A released defender can mineral walk without a ready town hall"
  ;; Without a grounded hall there is no return leg. Keep checking the
  ;; outward path, including when the worker already has a Move order.
  (define patch (at 800 'mineral-field 26.0 40.0 1500))
  (define (respond enemies move?)
    (define scv (hash-set (at 100 'scv 31.0 40.0 21) 'order-ability-id (if move? 16 0)))
    (define fp (build-frame-perception 5140 (list scv) '() enemies '() #:race 'Terran))
    (define-values (orders focus)
      (released-worker-orders fp '(100) '(100) '() (list patch) (lambda (x y) 'base-1)
                              30.0 40.0 in-fairplay-viewport?))
    (check-false focus)
    (map mld-intent-spec-target-unit-tag orders))
  (for ([moving? '(#f #t)])
    (check-equal? (respond '() moving?) '(800))
    (check-equal? (respond (list (at 99 'stalker 26.0 41.0 160)) moving?) '())))
