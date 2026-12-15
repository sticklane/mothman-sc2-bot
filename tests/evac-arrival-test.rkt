#lang racket/base
(require rackunit "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt")

;; The raid persists at the main. Some workers finish the move to the
;; natural, one remains in transit and the others have yet to leave.
(define (exercise mode)
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define bases
    (for/list ([x '(40.0 70.0)] [id '(200 201)])
      (hash 'id id 'type 'nexus 'x x 'y 40.0 'hp 1000 'build-progress 1.0)))
  (define minerals
    (for*/list ([x (if (eq? mode 'empty) '(34.0) '(34.0 76.0))] [i (in-range 8)])
      (hash 'id (+ (if (< x 40) 8000 9000) i) 'type 'mineral-field
            'x x 'y (+ 36.5 i) 'minerals 1500 'mineral-contents 1500)))
  (define (oracle tag x)
    (hash 'id tag 'type 'oracle 'x x 'y 40.0 'hp 100 'flying? #t))
  (define (step frame arrived?)
    (define workers
      (for/list ([i (in-range 12)])
        (hash 'id (+ 100 i) 'type 'probe 'hp 40 'max-hp 40 'shield 20
              'x (cond [(or (not arrived?) (> i 6)) 36.0] [(= i 6) 55.0] [(= i 4) 75.0] [else 68.0])
              'y (+ 37.25 (* 0.5 i)) 'order-ability-id (cond [(not arrived?) 3666] [(= i 5) 16] [else 0]))))
    (define attackers
      (cond [(= frame 9000) '()]
            [(and arrived? (eq? mode 'second-raid)) (list (oracle 300 34.0) (oracle 301 75.0))]
            [else (list (oracle 300 34.0))]))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Protoss 'frame frame
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
            'natural-x 70.0 'natural-y 40.0 'minerals 80 'gas 0
            'supply-used 12 'supply-cap 40 'expansion-pads '((40.0 . 40.0) (70.0 . 40.0))
            'ally-buildings bases 'mineral-patches minerals 'ally-units workers 'enemy-units attackers))
    (fairplay-step-result-wire-unit-commands
     (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result)))
  (void (step 9000 #f) (step 9004 #f))
  (define evac (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht))
  (check-true (hash-has-key? evac 100))
  (define orders (step 9200 #t))
  (check-true (hash-has-key? evac 105))
  (check-true (hash-has-key? evac 106))
  (check-true (hash-has-key? evac 109))
  (case mode
    [(clear)
     (for ([wid (in-range 100 105)]) (check-false (hash-has-key? evac wid)))
     (check-not-false
      (for*/or ([f (in-range 9200 9424 4)]
                [cmd (in-list (if (= f 9200) orders (step f #t)))])
        (and (= (fairplay-unit-cmd-ability-id cmd) 3666)
             (>= (fairplay-unit-cmd-target-unit-tag cmd) 9000)
             (for/or ([wid (in-list (fairplay-unit-cmd-unit-tags cmd))]) (<= 100 wid 104)))))]
    [else (check-true (hash-has-key? evac 100))]))
(for-each exercise '(clear second-raid empty))
