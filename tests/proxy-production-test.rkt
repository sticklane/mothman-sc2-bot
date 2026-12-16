#lang racket/base
(require racket/list rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define (record tag type x y hp [bp 1.0])
  (hash 'id tag 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress bp))

;; Four units are forward. Two Stalkers are still at home when the
;; Immortal spawns at the proxy. Observe both squad and wire decisions.
(define (sample-pvp threat #:proxy? [proxy? #t])
  (define rt (make-live-bot-runtime #:race 'Protoss #:bot-name 'Mothman-PC
                                    #:cheese-mode? proxy? #:cheese-profile (and proxy? 'pvp-proxy-robo-immortal)))
  (define probes
    (for/list ([i (in-range 22)])
      (hash-set (record (+ 500 i) 'probe 31.0 (+ 134.0 (* 0.4 i)) 20) 'order-ability-id 295)))
  (define rallies '())
  (define moves '())
  (define staging #f)
  (for ([f (in-range 4360 5640 4)])
    (define army
      (append
       (for/list ([i (in-range (if (< f 4950) 4 6))])
         (define forward? (and proxy? (< i 4)))
         (record (+ 200 i) (if (< i 2) 'zealot 'stalker)
                 (+ (if forward? 81.0 40.0) i) (if forward? 66.0 125.0) 80))
       (if (>= f 5400) (list (record 220 'immortal 86.0 54.0 200)) '())))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Protoss 'frame f
            'base-x 33.5 'base-y 138.5 'natural-x 31.5 'natural-y 113.5
            'enemy-x 142.5 'enemy-y 33.5 'enemy-natural-x 144.5 'enemy-natural-y 58.5
            'minerals 80 'gas 55 'supply-used (+ 22 (* 2 (length army)) (if (>= f 5400) 2 0)) 'supply-cap 47 'army-count (length army)
            'ally-buildings
            (list (record 100 'nexus 33.5 138.5 1000)
                  (record 101 'pylon 45.0 128.0 200)
                  (record 102 'gateway 41.5 125.5 500)
                  (record 103 'gateway 43.5 122.5 500)
                  (record 104 'cybernetics-core 43.5 133.5 550)
                  (record 105 'pylon 83.0 54.0 200)
                  (record 106 'robotics-facility 87.5 52.5 450 (if (< f 4512) 0.9 1.0)))
            'ally-units (append probes army)
            'enemy-buildings (list (record 655 'nexus 142.5 33.5 1000))
            'enemy-units (if (or (< f (if (eq? threat 'route) 5392 5560)) (eq? threat 'quiet)) '()
                             (for/list ([i (in-range (if (eq? threat 'home) 13 4))])
                               (record (+ 600 i) 'zealot (+ (case threat [(home) 30.0] [else 86.0]) i)
                                       (case threat [(home) 130.0] [else 58.0]) 100)))))
    (define out (step-live-bot-runtime! rt obs))
    (when (= f 5412)
      (set! staging (hash-ref (hash-ref out 'telemetry) 'reinforce-staging-tags)))
    (define cmds (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))
    (for ([c (in-list cmds)])
      (define tags (fairplay-unit-cmd-unit-tags c))
      (define ability (fairplay-unit-cmd-ability-id c))
      (cond
        [(= ability 3673)
         (for ([t (in-list tags)])
           (set! rallies (cons (cons t (rt-cheese-phase rt)) rallies)))]
        [(and (memv ability '(16 23)) (memv 220 tags))
         (set! moves (cons (list f tags (fairplay-unit-cmd-target-x c)) moves))])))
  (values rallies moves staging))

(test-case "Forward Robo joins its escort, then falls back on a breach"
  (define-values (rallies moves staging) (sample-pvp 'home))
  (check-not-false (member '(102 . build) rallies))
  (check-not-false (member '(103 . build) rallies))
  (check-false (member '(106 . build) rallies))
  (check-false (member '(106 . commit) rallies))
  (check-equal? (sort staging <) '(204 205))
  (define escort-orders (filter (lambda (m) (< (first m) 5560)) moves))
  (check-true (pair? escort-orders))
  (for ([m (in-list escort-orders)])
    (check-true (> (third m) 75.0))
    (check-not-false (memv 200 (second m)))
    (check-false (memv 204 (second m))))
  (check-true (for/or ([m (in-list moves)])
                (and (>= (first m) 5560) (< (third m) 50.0))))
  (check-not-false (member '(106 . fallback) rallies)))

(test-case "Enemies at the rendezvous prevent the small wave merging early"
  (define-values (_r _m staging) (sample-pvp 'route))
  (check-not-false (memv 220 staging)))

(test-case "A distant Robotics Facility outside a proxy opening still rallies"
  (define-values (rallies _m _s) (sample-pvp 'quiet #:proxy? #f))
  (check-not-false (assv 106 rallies)))
