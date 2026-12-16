#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt")

;; Move a Reaper pack out of the main over several tactical updates. Keep
;; the same engine so squad reassignment and previous orders survive.
(define (orders engine frame side qx rx lings #:other [other #f] #:nat [nat #f]
                #:support? [support? #f] #:pack [pack 5] #:focused? [focused? #t])
  (define (x dx) (+ 60.5 (* side dx)))
  (define (unit id sym dx dy hp)
    (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x (x dx) 'y (+ 70.5 dy) 'z 12.0
            'hp hp 'max-hp hp 'shield 0.0 'energy 0.0 'weapon-cooldown 0.0 'build-progress 1.0))
  (define allies
    (append (for/list ([i (in-range 2)]) (unit (+ i 1) 'queen qx (* i 1.5) 175.0))
            (for/list ([i (in-range lings)]) (unit (+ i 20) 'zergling (- qx 3.0) (* i 0.4) 35.0))
            (for/list ([i (in-range 5)]) (unit (+ i 50) 'drone -4.0 (* i 0.5) 40.0))
            (if support? (list (unit 66 'roach qx -1.5 145.0)) '())))
  (define enemies
    (append (for/list ([i (in-range pack)]) (unit (+ i 100) 'reaper rx (- i 2.0) 60.0))
            (if other (list (unit 200 'reaper other 0.0 60.0)) '())))
  (define halls (cons (unit 80 'hatchery 0.0 0.0 1500.0)
                      (if nat (list (unit 81 'hatchery nat 0.0 1500.0)) '())))
  (define fp (build-frame-perception frame allies halls enemies '() #:race 'Zerg))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame frame #:cam-x (if focused? (x qx) 1.0) #:cam-y 70.5 #:camera-fixated? focused?
     #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 1))
  (define result (step-tactics-engine! engine fp #f #f budget #f))
  (filter (lambda (b) (memv 1 (tactical-command-batch-unit-tags b)))
          (tactics-step-result-command-batches result)))

(define (shooting? bs)
  (and (pair? bs) (eq? (tactical-command-batch-kind (car bs)) 'batch-attack-unit)))

(for* ([side '(-1 1)] [lings '(0 7)])
  (test-case (format "Recall isolated Queens after the pack leaves, side ~a with ~a Zerglings" side lings)
    (define engine (make-tactics-engine-state))
    (for ([qx '(6.0 9.0 10.0 12.0 13.0 14.0 16.0 17.0 18.0 19.0 20.0)]
          [rx '(10.0 12.0 13.0 15.0 17.0 18.0 19.0 20.0 21.0 23.0 24.0)]
          [frame (in-range 4450 5000 24)])
      (define bs (orders engine frame side qx rx lings))
      (cond
        [(<= rx 18.0) (check-true (shooting? bs))]
        [(>= rx 21.0)
         (check-equal? (length bs) 1)
         (define b (car bs))
         (check-not-false (memv 2 (tactical-command-batch-unit-tags b)))
         (check-eq? (tactical-command-batch-kind b) 'batch-move)
         (check-= (tactical-command-batch-target-x b) 60.5 1.5)
         (check-= (tactical-command-batch-target-y b) 70.5 1.5)])))
  (test-case (format "A threatened expansion still gets help, side ~a with ~a Zerglings" side lings)
    (check-true (shooting? (orders (make-tactics-engine-state) 4800 side 18.0 24.0 lings #:nat 30.0))))
  (test-case (format "Engage the Reaper still inside the base, side ~a with ~a Zerglings" side lings)
    (define bs (orders (make-tactics-engine-state) 4800 side 14.0 24.0 lings #:other 12.0))
    (check-true (shooting? bs))
    (check-equal? (tactical-command-batch-target-tag (car bs)) 200)))

(for ([side '(-1 1)])
  (test-case (format "Keep firing with Roach support, side ~a" side)
    (check-true (shooting? (orders (make-tactics-engine-state) 4800 side 18.0 24.0 0 #:support? #t)))))


(for* ([side '(-1 1)] [focus? '(#t #f)] [pack '(1 2 5)])
  (test-case (format "Stop pursuit with ~a visible Reapers, side ~a, camera focused ~a"
                     pack side focus?)
    (define engine (make-tactics-engine-state))
    (for ([qx '(8.0 12.0 16.0 19.0 20.0 22.0)]
          [rx '(12.0 16.0 21.0 23.0 24.0 26.0)]
          [f (in-range 4300 4800 36)])
      (define bs (orders engine f side qx rx 5 #:pack pack #:focused? focus?))
      (cond
        [(and focus? (<= rx 16.0)) (check-true (shooting? bs))]
        [(>= rx 23.0)
         (check-equal? (length bs) 1)
         (define cmd (car bs))
         (check-eq? (tactical-command-batch-kind cmd) 'batch-move)
         (check-= (tactical-command-batch-target-x cmd) 60.5 1.5)
         (check-= (tactical-command-batch-target-y cmd) 70.5 1.5)]))))
