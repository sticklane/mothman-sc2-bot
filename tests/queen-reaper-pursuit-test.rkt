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

;; Zerglings peeled back at the edge of the base. The same Reaper order
;; kept both Queens walking forward even when neither could shoot.
(define (perimeter side focus? q1 q2 #:cooldown [cooldown 0.0] #:rx [rx 17.5]
                   #:wounded [wounded #f])
  (define (unit tag type dx dy hp)
    (hasheq 'id tag 'tag tag 'type type 'unit-type type
            'x (+ 60.5 (* side dx)) 'y (+ 70.5 dy) 'z (if (eq? type 'reaper) 12.5 12.0)
            'hp hp 'max-hp (case type [(queen) 175.0] [(reaper) 60.0] [else hp])
            'shield 0.0 'energy 0.0 'weapon-cooldown (if (= tag 1) cooldown 0.0)
            'build-progress 1.0))
  (define allies
    (append (list (unit 1 'queen q1 0.0 20.0) (unit 2 'queen q2 0.5 165.0))
            (for/list ([i (in-range 18)]) (unit (+ 10 i) 'zergling 5.0 (- (* i 0.3) 2.6) 35.0))
            (for/list ([i (in-range 8)]) (unit (+ 40 i) 'drone -4.0 (* i 0.4) 40.0))))
  (define enemies
    (for/list ([i (in-range 5)]) (unit (+ 100 i) 'reaper (+ rx i) (* 0.3 i) (if (equal? i wounded) 8.0 60.0))))
  (define fp (build-frame-perception 6072 allies (list (unit 80 'hatchery 0.0 0.0 1500.0))
                                     enemies '() #:race 'Zerg))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 6072 #:cam-x (if focus? (+ 60.5 (* side 10.0)) 1.0) #:cam-y 70.5
     #:camera-fixated? focus? #:focused-squad-id 'home-defense
     #:max-onscreen-batches 4 #:max-offscreen-batches 1))
  (tactics-step-result-command-batches
   (step-tactics-engine! (make-tactics-engine-state) fp #f #f budget #f)))
(define (for-queen bs tag)
  (filter (lambda (b) (memv tag (tactical-command-batch-unit-tags b))) bs))
(for ([side '(-1 1)])
  (for ([focus? '(#t #f)])
    (test-case (format "Return with the melee screen when neither Queen can fire, side ~a focused ~a" side focus?)
      (define bs (perimeter side focus? 6.0 8.0))
      (for ([tag '(1 2)])
        (define cmds (for-queen bs tag))
        (check-equal? (map tactical-command-batch-kind cmds) '(batch-move))
        (check-= (tactical-command-batch-target-x (car cmds)) 60.5 1.5))))
  (test-case (format "Only the Queen in ground range takes the shot, side ~a" side)
    (define bs (perimeter side #t 8.0 12.5))
    (check-equal? (map tactical-command-batch-kind (for-queen bs 1)) '(batch-move))
    (check-true (shooting? (for-queen bs 2))))
  (test-case (format "Cooling Queen withdraws while her partner fires, side ~a" side)
    (define bs (perimeter side #t 12.5 12.5 #:cooldown 12.0))
    (check-equal? (map tactical-command-batch-kind (for-queen bs 1)) '(batch-move))
    (check-true (shooting? (for-queen bs 2))))
  (test-case (format "Reapers in the base still draw both Queens, side ~a" side)
    (define bs (perimeter side #t 3.0 4.0 #:rx 11.0))
    (for ([tag '(1 2)]) (check-true (shooting? (for-queen bs tag))))))

(for ([side '(-1 1)])
  (test-case (format "Finish the weaker Reaper when both Queens can reach it, side ~a" side)
    (define bs (perimeter side #t 12.0 12.0 #:rx 16.5 #:wounded 1))
    (for ([tag '(1 2)])
      (define shots (for-queen bs tag))
      (check-true (shooting? shots))
      (check-equal? (tactical-command-batch-target-tag (car shots)) 101)))
  (test-case (format "A low-health Reaper cannot draw either Queen out of range, side ~a" side)
    (define bs (perimeter side #t 11.0 12.0 #:rx 16.5 #:wounded 1))
    (for ([tag '(1 2)])
      (define shots (for-queen bs tag))
      (check-true (shooting? shots))
      (check-equal? (tactical-command-batch-target-tag (car shots)) 100))))

(test-case "A wounded Reaper beyond the threatened base defense limit stays excluded"
  (define bs (perimeter 1 #t 13.0 13.0 #:rx 17.5 #:wounded 1))
  (for ([tag '(1 2)])
    (define shots (for-queen bs tag))
    (check-true (shooting? shots))
    (check-equal? (tactical-command-batch-target-tag (car shots)) 100)))
