#lang racket/base

(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt")

(define (unit tag kind x y [cd 0.0])
  (hasheq 'id tag 'tag tag 'type kind 'x x 'y y 'z 12.0
          'flying? (not (memq kind '(nexus marine)))
          'hp 120 'max-hp 120 'energy 0.0 'weapon-cooldown cd 'build-progress 1.0))

(define (orders distance #:frame [frame 48] #:engine [engine (make-tactics-engine-state)]
                #:home? [home? #f] #:reload [reload 0] #:enemy [enemy 'mutalisk]
                #:extra [extra '()] #:budget [cap 2] #:wing [wing 'phoenix])
  (define allies
    (for/list ([i (in-range 8)])
      (unit (+ 1 i) wing 87.0 (+ 97.0 (* i 0.25)) (if (< i reload) 9.0 0.0))))
  (define enemies
    (for/list ([i (in-range 14)])
      (unit (+ 100 i) enemy (+ 87.0 distance) (+ 96.5 (* i 0.25)))))
  (define bases (if home? (list (unit 30 'nexus 78.0 98.0)) '()))
  (define fp (build-frame-perception frame allies bases (append enemies extra) '() #:race 'Protoss))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame frame #:cam-x 87.0 #:cam-y 98.0 #:camera-fixated? #t
     #:focused-squad-id (if home? 'home-defense 'main-army)
     #:max-onscreen-batches cap #:max-offscreen-batches 1))
  (tactics-step-result-command-batches (step-tactics-engine! engine fp #f #f budget #f)))

(define (single-order bs kind)
  (check-equal? (map tactical-command-batch-kind bs) (list kind))
  (check-equal? (sort (tactical-command-batch-unit-tags (car bs)) <) (range 1 9))
  (car bs))

(test-case "Ready and reloading Phoenixes stay together and can still reach the flock"
  (for* ([home? '(#f #t)] [reload '(0 4 8)] [cap '(1 2)] [distance '(3.0 5.0 -5.0)])
    (define step (single-order (orders distance #:reload reload #:budget cap #:home? home?) 'batch-move))
    (define dx (- (tactical-command-batch-target-x step) 87.0))
    (check-true (< (* dx distance) 0))
    ;; Five tile weapon range plus both collision radii.
    (check-true (<= (abs (- distance dx)) 6.5))))

(test-case "Stop opening distance as soon as the flock falls behind"
  (define engine (make-tactics-engine-state))
  (single-order (orders 4.0 #:engine engine) 'batch-move)
  (single-order (orders 8.0 #:engine engine #:frame 72) 'batch-attack-unit)
  (single-order (orders 4.0 #:engine engine #:frame 96) 'batch-move))

(test-case "Preserve direct fire without a speed and range advantage or against unarmed air"
  (for ([kind '(corruptor phoenix)])
    (single-order (orders 4.0 #:enemy kind) 'batch-attack-unit))
  (single-order (orders 4.0 #:enemy 'overlord) 'batch-attack-pos)
  (single-order (orders 4.0 #:wing 'corruptor) 'batch-attack-unit))

(test-case "Do not fly into a second firing line"
  (single-order (orders 4.0 #:extra (list (unit 200 'marine 80.0 98.0))) 'batch-attack-unit)
  (single-order (orders 4.0 #:extra (list (unit 200 'marine 72.0 98.0))) 'batch-move))

(test-case "Ignore stale and false air contacts for movement and focus fire"
  (define near (unit 201 'mutalisk 91.0 98.0))
  (for ([u (list (hash-set near 'snapshot? #t)
                 (hash-set near 'display-type 2)
                 (hash-set near 'hallucination #t)
                 (hash-set near 'cloak 1))])
    (define b (single-order (orders 8.0 #:extra (list u)) 'batch-attack-unit))
    (check-true (<= 100 (tactical-command-batch-target-tag b) 113))))
