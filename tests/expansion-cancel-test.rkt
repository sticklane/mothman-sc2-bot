#lang racket/base
(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; The two Nexus positions and the nearby bunker come from the PvT replay.
;; Damage and progress are synthetic. Check what reached the wire.
(define (cancelled race mode)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall max-hp)
    (case race
      [(Protoss) (values 'probe 'nexus 2000)]
      [(Terran) (values 'scv 'command-center 1500)]
      [(Zerg) (values 'drone 'hatchery 1500)]))
  (define (unit id type x y hp maximum)
    (hasheq 'id id 'type type 'x x 'y y 'hp hp 'max-hp maximum))
  (define miners
    (for/list ([i (in-range 16)])
      (unit (+ 10 i) worker 70.0 (+ 169.0 (* 0.3 i)) 40 40)))
  (define main (hash-set (unit 100 hall 72.0 171.0 max-hp max-hp) 'build-progress 1.0))
  (define bunker (unit 300 'bunker 105.5 167.5 400 400))
  (define orders '())
  (for ([f (in-range 4376 4512 4)])
    (define dt (max 0 (- f 4440)))
    (define bp (if (eq? mode 'done) 1.0 (+ 0.18 (/ dt 1600.0))))
    (define hp (case mode
                 [(stable) 45]
                 [(healthy) (- 375 dt)]
                 [else (- 154 (* 2 dt))]))
    (define foundation
      (hash-set (unit 101 hall 98.5 173.5 hp max-hp) 'build-progress bp))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Terran
            'base-x 72.0 'base-y 171.0 'enemy-x 175.0 'enemy-y 76.0
            'natural-x 98.5 'natural-y 173.5 'map-width 248 'map-height 248
            'minerals 20 'gas 0 'supply-used 16 'supply-cap 22
            'ally-buildings (list main foundation)
            'ally-units miners 'enemy-buildings (list bunker) 'enemy-units '()))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
          #:when (= (fairplay-unit-cmd-ability-id cmd) 314))
      (set! orders (cons (cons f (fairplay-unit-cmd-unit-tags cmd)) orders))))
  orders)

(for ([race '(Protoss Zerg Terran)])
  (test-case (format "~a saves a collapsing expansion" race)
    (define issued (cancelled race 'falling))
    (check-true (pair? issued))
    (for ([row issued])
      (check-true (<= (if (eq? race 'Protoss) 4468 4480) (car row) 4508))
      (check-equal? (cdr row) '(101)))))
(for ([mode '(done stable healthy)])
  (test-case (format "keep a ~a Nexus" mode)
    (check-equal? (cancelled 'Protoss mode) '())))

(require "../lib/perception/frame-perception.rkt"
         "../lib/macro/expansion-cancel.rkt")

(define home (hash 'id 1 'type 'nexus 'hp 2000 'build-progress 1.0 'x 10 'y 20))
(define site (hash 'id 2 'type 'nexus 'hp 100 'max-hp 1000 'max-shield 1000
                   'shield 0 'build-progress 0.5 'x 30 'y 20))
(define (alerts b #:home [bases (list home)] #:hit [hit 4568])
  (expansion-alerts (build-frame-perception 4568 '() (cons b bases) '() '())
                    (hash 2 hit)))

(test-case "watch the site before committing to a refund"
  (check-equal? (alerts (hash-set site 'shield 120))
                (list (expansion-alert 2 30 20 #f)))
  (check-equal? (alerts site) (list (expansion-alert 2 30 20 #t)))
  (check-equal? (alerts (hash-set* site 'hp 190 'hull-hp 100 'shield 90 'max-hp 2000))
                (list (expansion-alert 2 30 20 #t))))
(test-case "no stale hit, last base, phantom, morph or halted-site cancellations"
  (check-equal? (alerts site #:hit 4564) '())
  (check-equal? (alerts site #:home '()) '())
  (check-equal? (alerts site #:home (list (hash-set home 'build-progress 0.8))) '())
  (check-equal? (alerts (hash-set site 'in-transit? #t)) '())
  (check-equal? (alerts (hash-set site 'type 'lair)) '())
  (check-equal? (alerts (hash-set* site 'type 'command-center 'halted #t)) '()))
