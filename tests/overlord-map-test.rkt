#lang racket/base
(require rackunit
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-abilities.rkt")

(define (unit tag type x y)
  (hash 'tag tag 'id tag 'type type 'x x 'y y 'hp 200.0 'max-hp 200.0
        'flying? (eq? type 'overlord) 'build-progress 1.0))

(define (orders us enemies #:state [st (make-squad-ability-state)]
                #:camera [camera #f] #:size [size '(132.0 . 136.0)])
  (define home (unit 100 'hatchery 22.0 115.0))
  (define fp (build-frame-perception 11616 us (list home) enemies '() #:race 'Zerg))
  (define sv (squad-view 'detectors-support 'stage (map (lambda (u) (hash-ref u 'id)) us)
                         #f 22.0 115.0 0.0 #f))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 11616 #:camera-fixated? (and camera #t)
     #:cam-x (if camera (car camera) 22.0) #:cam-y (if camera (cdr camera) 115.0)
     #:assigned-control-groups (hasheq 'detectors-support 3)))
  (define nav (hasheq 'base-x 22.0 'base-y 115.0 'nat-x 24.0 'nat-y 95.0
                      'enemy-x 110.0 'enemy-y 22.0))
  (parameterize ([current-tactical-map-size size])
    (step-detector-support-tether! st fp sv (list sv)
                                   (hasheqv 0 nav) budget #f)))

;; A cornered Overlord on Pylon was repeatedly ordered to y=147. The wire
;; could only send it to y=134, where it was already stationary.
(define trapped (unit 1 'overlord 3.0 134.0))
(define guards (list (unit 20 'stalker 7.0 127.0) (unit 21 'stalker 9.0 127.0)))
(test-case "Hold the corner when the only available paths approach the Stalkers"
  (check-equal? (orders (list trapped) guards) '()))

(test-case "An escape along the edge stays in bounds and increases separation"
  (define mover (unit 2 'overlord 65.0 132.0))
  (define enemy (unit 20 'stalker 74.0 126.0))
  (for ([camera (list #f '(60.0 . 130.0))])
    (define cmd (car (orders (list mover) (list enemy) #:camera camera)))
    (check-true (< (tactical-command-batch-target-x cmd) 65.0))
    (check-true (<= 132.0 (tactical-command-batch-target-y cmd) 134.0))))

(test-case "A corner hold leaves the other threatened Overlord free to escape"
  (define mover (unit 2 'overlord 65.0 80.0))
  (define enemy (unit 22 'stalker 74.0 80.0))
  (for ([us (list (list trapped mover) (list mover trapped))])
    (define cmd (car (orders us (cons enemy guards))))
    (check-equal? (tactical-command-batch-unit-tags cmd) '(2))
    (check-true (< (tactical-command-batch-target-x cmd) 65.0))))

(test-case "Quiet perimeter posts fit a non-square map before rounding"
  (define st (make-squad-ability-state))
  (define fleet
    (for/list ([i (in-range 10)]) (unit (+ 1 i) 'overlord (+ 15.0 i) 115.0)))
  (orders fleet '() #:state st)
  (define posts (hash-ref (squad-ability-overlord-scout-state st) 'ov-post-assignments))
  (check-true (>= (hash-count posts) 3))
  (for ([post (in-hash-values posts)])
    (check-true (<= 4.0 (vector-ref post 1) 128.0))
    (check-true (<= 4.0 (vector-ref post 2) 132.0))))

(test-case "Head-on pressure at the edge leaves a sideways escape past a second firing arc"
  (define mover (unit 2 'overlord 24.0 132.0))
  (define enemies (list (unit 20 'stalker 24.0 126.0) (unit 21 'stalker 34.0 129.0)
                        (unit 22 'zealot 22.0 131.0)))
  (define cmd (car (orders (list mover) enemies)))
  (check-true (< (tactical-command-batch-target-x cmd) 24.0))
  (check-equal? (tactical-command-batch-target-y cmd) 132.0))
