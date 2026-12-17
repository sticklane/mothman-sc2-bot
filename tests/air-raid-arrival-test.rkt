#lang racket/base
(require racket/list rackunit "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt")

(define (point id type x y hp)
  (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))

(define (after-shift type mode)
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define workers
    (for/list ([i (in-range 12)])
      (hash-set (point (+ i 100) 'drone 39.0 (+ 37.25 (* 0.5 i)) 40) 'order-ability-id 3666)))
  (define buildings (list (point 1 'hatchery 44.0 40.0 1500) (point 2 'hatchery 90.0 40.0 1500)
                          (point 3 'spore-crawler 40.0 40.0 400)))
  (define obs
    (hash 'race 'Zerg 'enemy-race (if (eq? type 'oracle) 'Protoss 'Terran) 'minerals 50 'gas 0
          'supply-used 12 'supply-cap 40 'mineral-harvesters 12
          'base-x 44.0 'base-y 40.0 'natural-x 90.0 'natural-y 40.0
          'enemy-x 140.0 'enemy-y 140.0
          'ally-buildings buildings 'expansion-pads '((44.0 . 40.0) (90.0 . 40.0))
          'mineral-patches
          (for/list ([i (in-range 8)])
            (hash 'id (+ 300 i) 'type 'mineral-field 'x 38.0
                  'y (+ 36.5 i) 'minerals 1500 'mineral-contents 1500))))
  (define (wave delta)
    (for/list ([i (in-range 2)])
      (hash-set* (point (+ 500 i) type (- 37.5 (* i 1.5)) (+ delta 40.0) 100)
                 'flying? #t 'cloak (if (and (eq? mode 'hidden) (not (zero? delta))) 1 2))))
  (define (step t ws enemies [structures buildings])
    (define result
      (step-live-bot-runtime! rt (hash-set* obs 'frame t 'ally-buildings structures
                                            'ally-units ws 'enemy-units enemies)))
    (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))]
               #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16) (pair? (cdr (fairplay-unit-cmd-unit-tags cmd)))))
      (list (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
  (step 11000 workers '())
  (define firsts (append* (for/list ([t (in-range 11020 11052 4)]) (step t workers (wave 0.0)))))

  (check-not-equal? firsts '())
  (define x (caar firsts))
  (define y (cadar firsts))
  (check-true (< 40.0 x 48.0))
  (check-true (> (abs (- y 40.0)) 4.0))
  ;; The Hatchery blocks a straight retreat. The group has reached the
  ;; flank it was actually sent to. Move the aircraft away by half a tile.
  (define ws
    (for/list ([w workers])
      (hash-set* w 'x x 'y (+ y (* 0.25 (- (hash-ref w 'y) 40.0)))
                 'order-ability-id (if (eq? mode 'idle) 0 16)
                 'order-target-x (if (eq? mode 'interrupted) 60.0 x) 'order-target-y y)))
  (define shifted (wave (if (< y 40.0) 0.5 -0.5)))
  (define enemies
    (if (eq? mode 'breach)
        (cons (hash-set* (car shifted) 'x (- x 2.0) 'y y) (cdr shifted))
        shifted))
  (append* (for/list ([t (in-range 11052 11140 4)])
             (step t ws enemies (if (eq? mode 'lost) (take buildings 2) buildings)))))

(for ([type '(oracle banshee)])
  (for ([mode '(idle moving)])
    (test-case (format "~a shifts away from ~a Drones under a Spore" type mode)
      (check-equal? (after-shift type mode) '())))
  (for ([mode '(interrupted lost breach)])
    (test-case (format "~a cover must be rechecked after ~a" type mode)
      (check-not-equal? (after-shift type mode) '()))))

(test-case "A hidden Banshee can no longer be held off by return fire"
  (check-not-equal? (after-shift 'banshee 'hidden) '()))
