#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/squad-registry.rkt")

(define (unit id sym x y [hp 100.0])
  (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x x 'y y 'z 12.0
          'hp hp 'max-hp hp 'shield 0.0 'energy 0.0 'weapon-cooldown 0.0 'build-progress 1.0))

(define (pack start n y)
  (for/list ([i (in-range n)])
    (unit (+ start i) 'zergling (+ 79.0 (modulo i 3))
          (+ y (* 0.8 (quotient i 3))) 35.0)))

(define (orders focus? #:progress [progress 1.0] #:queen? [queen? #t]
                #:count [count 12] #:enemy-y [enemy-y 82.5] #:ally-y [ally-y 71.0]
                #:more [more '()] #:friends [friends '()] #:extra [extra '()]
                #:engine [eng (make-tactics-engine-state)] #:frame [frame 2680])
  (define allies
    (append (pack 10 6 ally-y) friends
            (if queen? (list (unit 20 'queen 81.0 70.5 175)) '())))
  (define structures
    (append (list (unit 1 'hatchery 84.5 66.5 1500) (unit 2 'spawning-pool 87.5 70.5 1000))
            extra
            (if progress
                (list (hash-set (unit 3 'spine-crawler 80.0 70.0 300) 'build-progress progress))
                '())))
  (define fp (build-frame-perception frame allies structures (append (pack 100 count enemy-y) more)
                                     '() #:race 'Zerg))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame frame #:cam-x (if focus? 80.0 1.0) #:cam-y 77.0 #:camera-fixated? focus?
     #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 1))
  (define out (step-tactics-engine! eng fp #f #f budget #f))
  (for/list ([b (in-list (tactics-step-result-command-batches out))]
             #:when (member 10 (tactical-command-batch-unit-tags b)))
    b))

(define (holding? orders)
  (and (pair? orders)
       (for/and ([b orders])
         (and (eq? (tactical-command-batch-kind b) 'batch-move)
              (< (magnitude (make-rectangular (- (tactical-command-batch-target-x b) 80.0)
                                              (- (tactical-command-batch-target-y b) 70.0))) 7.0)))))

(define (attacking? orders)
  (and (pair? orders)
       (for/and ([b orders]) (and (memq (tactical-command-batch-kind b)
                                         '(batch-attack-unit batch-attack-pos)) #t))))

(for ([focus? '(#t #f)])
  (test-case (format "Hold outnumbered Zerglings under cover, focused ~a" focus?)
    (check-true (holding? (orders focus?)))
    (check-true (holding? (orders focus? #:queen? #f)))
    (check-true (holding? (orders focus? #:ally-y 76.0)))
    (check-true (holding? (orders focus? #:progress 0.9))))
  (test-case (format "Reopen combat when the pack reaches the base, focused ~a" focus?)
    (check-true (attacking? (orders focus? #:enemy-y 75.0)))
    (check-true (attacking? (orders focus? #:friends (list (unit 32 'drone 80.0 82.0)))))
    (check-true (attacking? (orders focus? #:ally-y 81.5)))
    (define split (orders focus? #:more (list (unit 199 'zergling 80.0 74.0))))
    (check-true (attacking? split))
    (if focus?
        (check-equal? (tactical-command-batch-target-tag (car split)) 199)
        (check-true (< (tactical-command-batch-target-y (car split)) 78.0))))
  (test-case (format "Recheck support as the same wave closes, focused ~a" focus?)
    (define eng (make-tactics-engine-state))
    (check-true (holding? (orders focus? #:engine eng #:progress 0.9)))
    (check-true (attacking? (orders focus? #:engine eng #:frame 2740 #:enemy-y 75.0)))
    (check-true (attacking? (orders focus? #:extra (list (unit 4 'spine-crawler 81.0 76.0 300))))))
  (test-case (format "Keep ordinary fights and missing cover unchanged, focused ~a" focus?)
    (check-true (attacking? (orders focus? #:count 3)))
    (check-true (attacking? (orders focus? #:progress #f)))
    ;; An unsupported group can also use its usual forward surround.
    (define bare (orders focus? #:progress 0.9 #:queen? #f))
    (check-true (or (attacking? bare)
                    (and (pair? bare)
                         (for/and ([b bare])
                           (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                (> (tactical-command-batch-target-y b) 80.0))))))
    (check-true (attacking? (orders focus? #:more (list (unit 199 'roach 81.0 83.0)))))
    (check-true (attacking? (orders focus? #:extra (list (unit 5 'hatchery 80.0 95.0)))))))
