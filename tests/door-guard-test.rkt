#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/squad-registry.rkt")

(define (unit id sym x y [hp 100.0])
  (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x x 'y y 'z 12.0
          'hp hp 'max-hp hp 'shield 0.0 'energy 0.0 'weapon-cooldown 0.0 'build-progress 1.0))
(define wall
  (list (unit 30 'nexus 124.5 48.5 1000.0)
        (unit 31 'pylon 121.0 58.0)
        (unit 32 'forge 126.5 59.5)
        (unit 33 'gateway 116.5 58.5)
        (unit 34 'cybernetics-core 120.5 61.5)
        (unit 35 'photon-cannon 122.0 54.0)
        (unit 36 'pylon 126.0 54.0)))
(define (result eng frame units bs enemies focus? plan)
  (define fp (build-frame-perception frame units bs enemies '() #:race 'Protoss))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame frame #:cam-x (if focus? 117.0 1.0) #:cam-y 57.0 #:camera-fixated? focus?
     #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 1))
  (step-tactics-engine! eng fp #f #f budget #f #:natural-wall plan))
(define (step eng frame units bs enemies [focus? #t] [plan #f])
  (tactics-step-result-command-batches (result eng frame units bs enemies focus? plan)))

(define (pack x y)
  (for/list ([i (in-range 8)])
    (unit (+ 100 i) 'zergling x (+ y (* 0.5 i)) 35.0)))
(define (guard eng)
  (hash-ref (hash-ref (squad-registry-tether-map (tactics-engine-state-registry eng)) 0)
            'choke-door-tag))
(define (commands-for tag orders)
  (filter (lambda (b) (memv tag (tactical-command-batch-unit-tags b))) orders))

;; With one Nexus the natural defaults to the main. The Pylon and Core
;; have a one-tile gap but the Zerglings have already entered production.
(for* ([n '(1 2)] [focus? '(#t #f)])
  (test-case (format "Defend inside the base with ~a defenders, camera focused ~a" n focus?)
    (define eng (make-tactics-engine-state))
    (define units (take (list (unit 1 'zealot 115.5 56.0) (unit 2 'zealot 115.0 55.0)) n))
    (define attacks 0)
    (for ([f (in-range 6908 6972 4)])
      (define out (result eng f units wall (pack 111.0 54.0) focus? #f))
      (define orders (tactics-step-result-command-batches out))
      (for ([req (in-list (tactics-step-result-camera-requests out))])
        (check-not-equal? (cons (camera-salience-request-focus-x req)
                                (camera-salience-request-focus-y req))
                          '(120.75 . 59.75)))
      (check-false (guard eng))
      (for ([b (in-list orders)])
        (check-false (and (eq? (tactical-command-batch-kind b) 'batch-move)
                          (< (abs (- (tactical-command-batch-target-x b) 120.75)) 1.0)
                          (< (abs (- (tactical-command-batch-target-y b) 59.75)) 1.0)))
        (when (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
          (set! attacks (add1 attacks)))))
    (when focus? (check-true (positive? attacks)))))

(define plan (hasheq 'slot-1 '(116.5 . 58.5) 'slot-2 '(120.5 . 58.5) 'door '(118.5 . 58.5)))
(define buildings (list (car wall) (unit 33 'gateway 116.5 58.5)
                        (unit 34 'cybernetics-core 120.5 58.5)))

(test-case "Hold an occupied wall against an approach, release on breach and restore after clearing"
  (define eng (make-tactics-engine-state))
  (define units (list (unit 1 'zealot 118.5 58.5)))
  (define (hold f enemies)
    (define orders (step eng f units buildings enemies #t plan))
    (check-equal? (guard eng) 1)
    (check-equal? (map tactical-command-batch-kind (commands-for 1 orders)) '(batch-hold)))
  (hold 7100 '())
  (hold 7112 (pack 118.5 62.0))
  (define breached (step eng 7124 units buildings (pack 123.0 49.0) #t plan))
  (check-false (guard eng))
  (check-false (member 'batch-hold (map tactical-command-batch-kind breached)))
  (hold 7352 '()))

(test-case "A passing Zealot stays free to fight while the guard returns"
  (define eng (make-tactics-engine-state))
  (define first (unit 1 'zealot 117.0 54.0))
  (define second (unit 2 'zealot 118.5 58.5))
  (define enemy (list (unit 100 'zergling 118.5 62.0)))
  (define start (step eng 7600 (list first) buildings enemy #t plan))
  (check-equal? (map tactical-command-batch-kind (commands-for 1 start)) '(batch-move))
  (for ([frame (in-range 7604 7640 4)])
    (define bs (step eng frame (list first second) buildings enemy #t plan))
    (check-equal? (guard eng) 1)
    (for ([b (in-list (commands-for 1 bs))])
      (check-eq? (tactical-command-batch-kind b) 'batch-move)
      (check-equal? (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b))
                    (hash-ref plan 'door)))
    (check-equal? (map tactical-command-batch-kind (commands-for 2 bs)) '(batch-attack-unit))))
