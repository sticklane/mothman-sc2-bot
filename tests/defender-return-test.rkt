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
