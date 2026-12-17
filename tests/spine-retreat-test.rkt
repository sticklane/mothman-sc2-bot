#lang racket/base
(require rackunit racket/list racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/order-ledger.rkt")

(define (unit tag sym x y)
  (hasheq 'id tag 'tag tag 'type sym 'unit-type sym 'x x 'y y
          'display-type 1 'hp 100.0 'max-hp 100.0 'build-progress 1.0
          'flying? (eq? sym 'oracle)))

;; The melee screen and the Lurker are not necessarily on the same axis.
(define (dodge side axis budget #:state [state 'retreat] #:offset [offset 2.0]
               #:effect [effect 'lurker-spines] #:alliance [alliance 4])
  (define (xy forward lateral)
    (define x (+ 80.0 (* side forward)))
    (define y (+ 80.0 lateral))
    (if (eq? axis 'x) (values x y) (values y x)))
  (define (place id kind f l)
    (define-values (x y) (xy f l))
    (unit id kind x y))
  (define allies
    (cons (place 20 'oracle 0.0 0.0)
          (for/list ([i (in-range 8)])
            (place (+ 1 i) (if (< i 6) 'adept 'immortal) 0.0 (- (* 0.5 i) 1.75)))))
  (define enemies (list (place 30 'hydralisk 5.0 4.0)
                        (place 31 'lurker-mp-burrowed 8.0 0.0)))
  (define-values (hx hy) (xy offset 0.0))
  (define reg (make-squad-registry))
  (define tags (map (lambda (u) (hash-ref u 'tag)) allies))
  (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
  (define sq (hash-ref (squad-registry-squads reg) 'main-army))
  (set-squad-record-state! sq state)
  (set-squad-record-state-entered-frame! sq 2400)
  (define fp (build-frame-perception 2500 allies '() enemies '() #:race 'Protoss))
  (define batches
    (step-squad-micro!
     reg (make-squad-ability-state) fp
     (list (squad-view 'main-army state tags #f 80.0 80.0 23.0 #f))
     (make-default-fairplay-tactical-budget
      #:frame 2500 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
      #:focused-squad-id 'main-army #:max-onscreen-batches budget #:max-offscreen-batches 0)
     (make-order-ledger)
     #:effects (list (hasheq 'type effect 'x hx 'y hy 'radius 2.0 'alliance alliance))))
  (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'aoe-dodge)) batches))

(test-case "Dodge across the spines and keep retreating past the firing line"
  (for* ([side '(-1.0 1.0)] [axis '(x y)] [budget '(1 2)])
    (define moves (dodge side axis budget))
    (check-equal? (length moves) budget)
    (check-equal? (sort (append-map tactical-command-batch-unit-tags moves) <) '(1 2 3 4 5 6 7 8))
    (for ([b moves])
      (define x (- (tactical-command-batch-target-x b) 80.0))
      (define y (- (tactical-command-batch-target-y b) 80.0))
      (define forward (* side (if (eq? axis 'x) x y)))
      (define lateral (if (eq? axis 'x) y x))
      (check-true (<= forward -4.5))
      (check-true (> (abs lateral) 2.0)))))

(test-case "Friendly spines are harmless, friendly Storm still hurts"
  (for ([alliance '(1 2)])
    (check-equal? (dodge 1.0 'x 2 #:alliance alliance) '())
    (check-true (pair? (dodge 1.0 'x 2 #:effect 'psi-storm #:alliance alliance)))))

(test-case "A committed squad keeps its lateral escape without a forced withdrawal"
  (define moves (dodge 1.0 'x 2 #:state 'commit #:offset 0.0))
  (check-equal? (length moves) 2)
  (for ([b moves])
    (define x (- (tactical-command-batch-target-x b) 80.0))
    (define y (- (tactical-command-batch-target-y b) 80.0))
    (check-true (> (+ (sqr x) (sqr y)) (sqr 2.0)))
    (check-true (> x -4.5))))
