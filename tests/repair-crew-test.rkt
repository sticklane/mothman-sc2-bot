#lang racket/base
(require rackunit racket/list racket/set
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt")

(define (unit tag sym x y hp [maximum hp])
  (hasheq 'id tag 'tag tag 'type sym 'unit-type sym 'x x 'y y 'hp hp
          'max-hp maximum 'build-progress 1.0))
(define hub (unit 1 'orbital-command 98.5 173.5 1500))
(define depot (unit 2 'supply-depot-lowered 105.0 170.0 101 400))
(define anchor (unit 50 'siege-tank 100.0 170.0 174 175))
;; The Tank opens the repair pass. It has too little damage to need a crew.
(define stalker (unit 3 'stalker 108.0 163.9 80))
(define crew
  (for/list ([tag (in-range 100 124)])
    (unit tag 'scv (+ 97.0 (* 0.5 (modulo tag 6))) (+ 171.0 (* 0.5 (modulo tag 4))) 45)))
(define (busy w target)
  (hash-set* w 'order-ability-id 316 'order-target-id target
             'orders (list (hash 'ability-id 316 'target-unit-tag target))))
(define (step ws #:targets [targets (list depot)] #:threats [enemies '()] #:flee [flee '()])
  (define frame 13500)
  (define fp (build-frame-perception frame (cons anchor ws) (cons hub targets) enemies '() #:race 'Terran))
  (define budget
    (make-default-fairplay-tactical-budget #:frame frame #:cam-x 102.0 #:cam-y 171.0
                                           #:focused-squad-id 'main-army #:max-onscreen-batches 8))
  (define out (step-tactics-engine! (make-tactics-engine-state) fp #f #f budget #f
                                    #:evacuating-workers (list->mutable-seteqv flee)))
  (for*/list ([cmd (in-list (tactics-step-result-command-batches out))]
              #:when (eq? (tactical-command-batch-ability-sym cmd) 'repair)
              [id (in-list (tactical-command-batch-unit-tags cmd))])
    (cons id (tactical-command-batch-target-tag cmd))))

(test-case "Count each SCV once, including distant and queued repair orders"
  (define walking (hash-set (busy (car crew) 2) 'x 78.0))
  (define queued (hash-set* (cadr crew) 'x 79.0 'order-ability-id 16
                            'orders (list (hash 'ability-id 3685 'target-tag 2))))
  (define workers (list* walking queued (cddr crew)))
  (check-equal? (length (step crew)) 2)
  (check-equal? (length (step (cons walking (cdr crew)))) 1)
  (check-equal? (step workers) '())
  (check-equal? (length (step workers #:flee '(100))) 1)
  (define other (hash-set* depot 'id 5 'tag 5 'x 106.0))
  (check-equal? (map cdr (step workers #:targets (list depot other))) '(5 5)))

(test-case "Existing crews do not get reassigned or pull fresh workers past the group cap"
  (define fort (unit 4 'bunker 105.0 170.0 180 400))
  (define ws (append (for/list ([w (in-list (take crew 4))]) (hash-set (busy w 4) 'x 80.0))
                     (drop crew 4)))
  (check-equal? (step ws #:targets (list fort)) '())
  (check-equal? (length (step ws #:targets (list fort) #:flee '(102))) 1)
  (check-equal? (step (map (lambda (w) (busy w 4)) crew) #:targets (list fort depot)) '()))

(test-case "Unopposed ranged fire on the building keeps a repair crew away"
  (for ([s '(supply-depot-lowered supply-depot barracks)])
    (define b (hash-set* depot 'type s 'unit-type s))
    (check-equal? (step crew #:targets (list b) #:threats (list stalker)) '()))
  (define cover (unit 60 'siege-tank-sieged 100.0 170.0 175))
  (check-equal? (length (step (cons cover crew) #:threats (list stalker))) 2)
  (for ([safe (list (hash-set stalker 'y 159.0) (hash-set stalker 'display-type 2)
                    (hash-set stalker 'hallucination? #t)
                    (hash-set* stalker 'type 'corruptor 'unit-type 'corruptor 'flying? #t))])
    (check-equal? (length (step crew #:threats (list safe))) 2))
  (check-true (pair? (step crew #:targets (list (unit 4 'bunker 105.0 170.0 180 400))
                           #:threats (list stalker)))))

;; Feed back the exact tags selected at the wire. Reverse observation order
;; each step so accidental reselection of the first two cannot pass the test.
(test-case "Consecutive small repair batches cannot drain the line"
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define active (mutable-seteqv))
  (define (simulate first last)
    (for ([f (in-range first last 4)])
      (define obs
        (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
              'base-x 98.5 'base-y 173.5 'enemy-x 33.0 'enemy-y 42.0
              'natural-x 72.5 'natural-y 171.5 'minerals 80 'gas 0 'supply-used 24 'supply-cap 40
              'mineral-patches (for/list ([i (in-range 8)])
                                 (hash-set (unit (+ 8000 i) 'mineral-field 93.0 (+ 170.0 i) 1500)
                                           'mineral-contents 1500))
              'ally-buildings (list hub depot)
              'ally-units (cons anchor (for/list ([w (in-list (if (zero? (modulo f 8)) crew (reverse crew)))])
                            (if (set-member? active (hash-ref w 'id))
                                (hash-set (busy w 2) 'x 104.0)
                                (hash-set* w 'order-ability-id 295 'order-target-id 8000))))
              'enemy-units '()))
      (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
      (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
             #:when (and (memv (fairplay-unit-cmd-ability-id cmd) '(316 3685))
                         (eqv? (fairplay-unit-cmd-target-unit-tag cmd) 2))
             [tag (in-list (fairplay-unit-cmd-unit-tags cmd))])
        (set-add! active tag))))
  (simulate 13460 13580)
  (check-equal? (set-count active) 2)
  (set-remove! active (set-first active))
  (simulate 13580 13700)
  (check-equal? (set-count active) 2))
